// SPDX-License-Identifier: MIT
#import <Preferences/PSListController.h>
#import <UIKit/UIKit.h>

@interface GeminiWeb2APIRootListController : PSListController
@end

@implementation GeminiWeb2APIRootListController

- (NSArray *)specifiers {
    if (_specifiers == nil) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)openAdminPanel {
    NSURL *url = [NSURL URLWithString:@"http://127.0.0.1:8083/admin"];
    if (url != nil) {
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
    }
}

@end
