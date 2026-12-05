// SPDX-License-Identifier: MIT
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <fcntl.h>
#import <notify.h>
#import <os/log.h>
#import <signal.h>
#import <spawn.h>
#import <sys/wait.h>
#import <unistd.h>

#import "ApelinBootstrap.h"

extern char **environ;

static NSString *const kPackageID = @"com.daylight.gemini-web2api";
static const char *const kNotifyChanged = "com.daylight.gemini-web2api/changed";
static NSString *const kDataDir = @"/var/mobile/Library/Application Support/gemini-web2api";
static NSString *const kConfigPath = @"/var/mobile/Library/Application Support/gemini-web2api/config.json";
static NSString *const kDBPath = @"/var/mobile/Library/Application Support/gemini-web2api/gemini.db";
static NSString *const kLogPath = @"/var/mobile/Library/Application Support/gemini-web2api/server.log";
static NSString *const kBinaryRelPath = @"/usr/bin/gemini-web2api";

static os_log_t gLog;
static dispatch_queue_t gQueue;
static pid_t gChildPid = -1;
static dispatch_source_t gProcSource = nil;
static BOOL gDesiredEnabled = YES;
static BOOL gShuttingDown = NO;
static uint64_t gRestartGen = 0;

static BOOL readServiceEnabled(void) {
    CFStringRef domain = (__bridge CFStringRef)kPackageID;
    CFPreferencesAppSynchronize(domain);
    CFPropertyListRef val = CFPreferencesCopyAppValue(CFSTR("enabled"), domain);
    if (val == NULL) {
        return YES;
    }
    BOOL enabled = YES;
    if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
        enabled = CFBooleanGetValue((CFBooleanRef)val);
    } else if (CFGetTypeID(val) == CFNumberGetTypeID()) {
        int n = 1;
        CFNumberGetValue((CFNumberRef)val, kCFNumberIntType, &n);
        enabled = (n != 0);
    }
    CFRelease(val);
    return enabled;
}

static void ensureDataAndConfig(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    if (![fm fileExistsAtPath:kDataDir]) {
        if (![fm createDirectoryAtPath:kDataDir withIntermediateDirectories:YES attributes:nil error:&err]) {
            os_log_error(gLog, "Failed to create data directory: %{public}@", err);
        }
    }
    if (![fm fileExistsAtPath:kConfigPath]) {
        NSString *defaultJSON = @"{\"host\":\"127.0.0.1\",\"port\":8083}\n";
        if (![defaultJSON writeToFile:kConfigPath atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
            os_log_error(gLog, "Failed to write default config.json: %{public}@", err);
        }
    }
}

static void startChildLocked(void);

static void scheduleRestartLocked(uint64_t delaySeconds) {
    uint64_t gen = ++gRestartGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySeconds * NSEC_PER_SEC)), gQueue, ^{
        if (gen == gRestartGen && gDesiredEnabled && !gShuttingDown && gChildPid <= 0) {
            startChildLocked();
        }
    });
}

static void startChildLocked(void) {
    if (gChildPid > 0 || !gDesiredEnabled || gShuttingDown) {
        return;
    }

    ensureDataAndConfig();
    chdir(kDataDir.UTF8String);

    NSString *binPath = ApelinBootstrapPath(kBinaryRelPath);
    if (binPath == nil || ![[NSFileManager defaultManager] isExecutableFileAtPath:binPath]) {
        os_log_error(gLog, "Service binary missing or not executable: %{public}@", binPath ?: @"(nil)");
        scheduleRestartLocked(5);
        return;
    }

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, kLogPath.UTF8String, O_WRONLY | O_CREAT | O_APPEND, 0644);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, kLogPath.UTF8String, O_WRONLY | O_CREAT | O_APPEND, 0644);

    char *argv[] = {
        (char *)binPath.UTF8String,
        "--config",
        (char *)kConfigPath.UTF8String,
        "--db",
        (char *)kDBPath.UTF8String,
        NULL
    };

    pid_t pid = -1;
    int rc = posix_spawn(&pid, binPath.UTF8String, &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);

    if (rc != 0 || pid <= 0) {
        os_log_error(gLog, "posix_spawn failed with errno %d", rc);
        scheduleRestartLocked(3);
        return;
    }

    gChildPid = pid;
    os_log(gLog, "Started gemini-web2api pid=%d", pid);

    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT, gQueue);
    gProcSource = source;
    dispatch_source_set_event_handler(source, ^{
        int status = 0;
        waitpid(pid, &status, WNOHANG);
        if (gProcSource == source) {
            dispatch_source_cancel(source);
            gProcSource = nil;
        }
        if (gChildPid == pid) {
            gChildPid = -1;
        }
        os_log(gLog, "gemini-web2api pid=%d exited status=%d", pid, status);
        if (gDesiredEnabled && !gShuttingDown) {
            scheduleRestartLocked(2);
        }
    });
    dispatch_resume(source);
}

static void stopChildLocked(BOOL waitSync) {
    gRestartGen++;
    pid_t pid = gChildPid;
    if (pid <= 0) {
        return;
    }

    os_log(gLog, "Stopping gemini-web2api pid=%d", pid);
    kill(pid, SIGTERM);

    if (waitSync) {
        int status = 0;
        for (int i = 0; i < 30; i++) {
            pid_t r = waitpid(pid, &status, WNOHANG);
            if (r == pid || r == -1) {
                gChildPid = -1;
                return;
            }
            usleep(100000);
        }
        kill(pid, SIGKILL);
        waitpid(pid, &status, 0);
        gChildPid = -1;
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), gQueue, ^{
        if (gChildPid == pid) {
            os_log_error(gLog, "Force killing gemini-web2api pid=%d after timeout", pid);
            kill(pid, SIGKILL);
        }
    });
}

static void reconcileStateLocked(void) {
    BOOL enabled = readServiceEnabled();
    gDesiredEnabled = enabled;
    os_log(gLog, "Reconcile state: enabled=%d pid=%d", enabled ? 1 : 0, gChildPid);
    if (enabled) {
        startChildLocked();
    } else {
        stopChildLocked(NO);
    }
}

static void installSignalHandler(int sig) {
    signal(sig, SIG_IGN);
    dispatch_source_t sigSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)sig, 0, gQueue);
    dispatch_source_set_event_handler(sigSource, ^{
        os_log(gLog, "Received signal %d, shutting down", sig);
        gShuttingDown = YES;
        gDesiredEnabled = NO;
        stopChildLocked(YES);
        exit(0);
    });
    dispatch_resume(sigSource);
    // Keep source alive for process lifetime.
    (void)CFBridgingRetain(sigSource);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        gLog = os_log_create(kPackageID.UTF8String, "launcher");
        gQueue = dispatch_queue_create("com.daylight.gemini-web2api.launcher", DISPATCH_QUEUE_SERIAL);

        signal(SIGPIPE, SIG_IGN);
        installSignalHandler(SIGTERM);
        installSignalHandler(SIGINT);

        int notifyToken = 0;
        notify_register_dispatch(kNotifyChanged, &notifyToken, gQueue, ^(int token) {
            (void)token;
            reconcileStateLocked();
        });

        dispatch_async(gQueue, ^{
            reconcileStateLocked();
        });

        dispatch_main();
    }
    return 0;
}
