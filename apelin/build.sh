#!/bin/sh
set -eu

: "${APELIN_PACKAGE_DIR:?run this through apelin_project_build}"
: "${APELIN_PROJECT_ROOT:?}" "${APELIN_BOOTSTRAP:?}" "${APELIN_ARCHITECTURE:?}"
: "${APELIN_BUILD_ID:?}" "${TMPDIR:?}"
: "${APELIN_PREFIX?}"

stage="$(mktemp -d "${TMPDIR:?}/stage.XXXXXX")"
trap 'rm -rf -- "${stage:?}"' EXIT

case "${APELIN_BOOTSTRAP}" in
  rootless)
    ROOTFS=""
    BOOTSTRAP_DEF="-DAPELIN_BOOTSTRAP_ROOTLESS=1"
    ARCHES="arm64 arm64e"
    ;;
  roothide)
    ROOTFS="/rootfs"
    BOOTSTRAP_DEF="-DAPELIN_BOOTSTRAP_ROOTHIDE=1"
    ARCHES="arm64e"
    ;;
  *)
    echo "Unsupported APELIN_BOOTSTRAP: ${APELIN_BOOTSTRAP}" >&2
    exit 1
    ;;
esac

VERSION="$(sed -n 's/^const Version = "\(.*\)"$/\1/p' internal/app/server.go)"
if [ -z "${VERSION}" ]; then
  VERSION="1.0.0"
fi

GO_BIN="${GEMINI_WEB2API_BIN:-}"
if [ -z "${GO_BIN}" ]; then
  if [ -f "gemini-web2api-ios-arm64" ]; then
    GO_BIN="gemini-web2api-ios-arm64"
  elif [ -f "Attachments/5e3e5d0f-383d-4c0a-a21f-e654cbfa01ef" ]; then
    GO_BIN="Attachments/5e3e5d0f-383d-4c0a-a21f-e654cbfa01ef"
  else
    echo "Missing gemini-web2api-ios-arm64 binary" >&2
    exit 1
  fi
fi

mkdir -p \
  "${stage:?}/DEBIAN" \
  "${stage:?}${APELIN_PREFIX}/usr/bin" \
  "${stage:?}${APELIN_PREFIX}/usr/libexec" \
  "${stage:?}${APELIN_PREFIX}/Library/LaunchDaemons" \
  "${stage:?}${APELIN_PREFIX}/Library/PreferenceBundles/GeminiWeb2APIPrefs.bundle" \
  "${stage:?}${APELIN_PREFIX}/Library/PreferenceLoader/Preferences"

CLANG="${IOS_CLANG:-clang}"
compile_ios() {
  if [ -n "${IPHONEOS_SDK:-}" ]; then
    "${CLANG}" -isysroot "${IPHONEOS_SDK}" -miphoneos-version-min=15.0 "$@"
  else
    "${CLANG}" "$@"
  fi
}

sign_bin() {
  bin="$1"
  ent="${2:-}"
  if command -v ldid >/dev/null 2>&1; then
    if [ -n "${ent}" ]; then
      ldid "-S${ent}" "${bin}"
    else
      ldid -S "${bin}"
    fi
  else
    if [ -n "${ent}" ]; then
      codesign --force --sign - --entitlements "${ent}" "${bin}"
    else
      codesign --force --sign - "${bin}"
    fi
    codesign -v --all-architectures "${bin}"
  fi
}

# 1. Build launcher daemon
launcher_slices=""
for arch in ${ARCHES}; do
  out="${stage:?}/launcher_${arch}"
  compile_ios -arch "${arch}" -fobjc-arc -O2 ${BOOTSTRAP_DEF} \
    -framework Foundation -framework CoreFoundation \
    ios/launcher/main.m -o "${out}"
  launcher_slices="${launcher_slices} ${out}"
done
launcher_dst="${stage:?}${APELIN_PREFIX}/usr/libexec/gemini-web2api-launcher"
if [ "${APELIN_BOOTSTRAP}" = "rootless" ]; then
  lipo -create ${launcher_slices} -output "${launcher_dst}"
else
  cp "${stage:?}/launcher_arm64e" "${launcher_dst}"
fi
rm -f ${launcher_slices}
chmod 0755 "${launcher_dst}"
sign_bin "${launcher_dst}" ios/packaging/Tool.entitlements

# 2. Build PreferenceBundle
prefs_slices=""
for arch in ${ARCHES}; do
  out="${stage:?}/prefs_${arch}"
  compile_ios -arch "${arch}" -bundle -fobjc-arc -O2 ${BOOTSTRAP_DEF} \
    -Iios/prefs/support/include -Fios/prefs/support/stubs \
    -framework Foundation -framework UIKit -framework Preferences \
    ios/prefs/RootListController.m -o "${out}"
  prefs_slices="${prefs_slices} ${out}"
done
prefs_bundle="${stage:?}${APELIN_PREFIX}/Library/PreferenceBundles/GeminiWeb2APIPrefs.bundle"
prefs_dst="${prefs_bundle}/GeminiWeb2APIPrefs"
if [ "${APELIN_BOOTSTRAP}" = "rootless" ]; then
  lipo -create ${prefs_slices} -output "${prefs_dst}"
else
  cp "${stage:?}/prefs_arm64e" "${prefs_dst}"
fi
rm -f ${prefs_slices}
chmod 0755 "${prefs_dst}"
sign_bin "${prefs_dst}"

cp ios/prefs/Resources/Info.plist "${prefs_bundle}/Info.plist"
cp ios/prefs/Resources/Root.plist "${prefs_bundle}/Root.plist"
cp ios/prefs/Resources/icon.png "${prefs_bundle}/icon.png"
cp ios/prefs/Resources/icon@2x.png "${prefs_bundle}/icon@2x.png"
cp ios/prefs/Resources/icon@3x.png "${prefs_bundle}/icon@3x.png"
chmod 0644 "${prefs_bundle}/Info.plist" "${prefs_bundle}/Root.plist" "${prefs_bundle}/icon.png" "${prefs_bundle}/icon@2x.png" "${prefs_bundle}/icon@3x.png"

cp ios/prefs/entry.plist "${stage:?}${APELIN_PREFIX}/Library/PreferenceLoader/Preferences/GeminiWeb2APIPrefs.plist"
chmod 0644 "${stage:?}${APELIN_PREFIX}/Library/PreferenceLoader/Preferences/GeminiWeb2APIPrefs.plist"

# 3. Install and sign Go service binary
go_dst="${stage:?}${APELIN_PREFIX}/usr/bin/gemini-web2api"
cp "${GO_BIN}" "${go_dst}"
chmod 0755 "${go_dst}"
sign_bin "${go_dst}" ios/packaging/Tool.entitlements

# 4. Render LaunchDaemon plist and maintainer scripts
sed -e "s|@PREFIX@|${APELIN_PREFIX}|g" -e "s|@ROOTFS@|${ROOTFS}|g" \
  ios/packaging/com.daylight.gemini-web2api.plist \
  > "${stage:?}${APELIN_PREFIX}/Library/LaunchDaemons/com.daylight.gemini-web2api.plist"
chmod 0644 "${stage:?}${APELIN_PREFIX}/Library/LaunchDaemons/com.daylight.gemini-web2api.plist"

sed -e "s|@PREFIX@|${APELIN_PREFIX}|g" -e "s|@ROOTFS@|${ROOTFS}|g" \
  ios/packaging/postinst > "${stage:?}/DEBIAN/postinst"
chmod 0755 "${stage:?}/DEBIAN/postinst"
sh -n "${stage:?}/DEBIAN/postinst"

sed -e "s|@PREFIX@|${APELIN_PREFIX}|g" -e "s|@ROOTFS@|${ROOTFS}|g" \
  ios/packaging/prerm > "${stage:?}/DEBIAN/prerm"
chmod 0755 "${stage:?}/DEBIAN/prerm"
sh -n "${stage:?}/DEBIAN/prerm"

# 5. Write DEBIAN/control
cat > "${stage:?}/DEBIAN/control" <<EOF
Package: com.daylight.gemini-web2api
Name: Gemini Web2API
Version: ${VERSION}
Architecture: ${APELIN_ARCHITECTURE}
Author: Daylight
Maintainer: Daylight
Section: System
Depends: preferenceloader
Description: Gemini Web2API local service (127.0.0.1:8083) with LaunchDaemon and Settings toggle.
EOF
chmod 0644 "${stage:?}/DEBIAN/control"

# 6. Build single .deb into APELIN_PACKAGE_DIR
dpkg-deb -b --root-owner-group "${stage:?}" "${APELIN_PACKAGE_DIR:?}/"
