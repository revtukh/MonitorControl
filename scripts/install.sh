#!/bin/sh
# Build this fork of MonitorControl and install it to /Applications, replacing the running copy.
# Signs with the first "Apple Development" certificate in the login keychain, so the team ID
# stays out of git and macOS keeps the Accessibility permission between builds.
set -eu
cd "$(dirname "$0")/.."

TEAM=$(security find-certificate -c "Apple Development" -p \
  | openssl x509 -noout -subject \
  | sed -n 's/.*OU *= *\([A-Z0-9]\{10\}\).*/\1/p')
[ -n "$TEAM" ] || { echo "No Apple Development certificate found" >&2; exit 1; }

# Derived data lives outside the repo: the SwiftLint build phase lints the whole project folder.
DD="$HOME/Library/Developer/Xcode/DerivedData/MonitorControl-fork"

# The "Increase Build Number" phase bumps CFBundleVersion on every build; keep git clean.
BUILD_NUMBER=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" MonitorControl/Info.plist)
restore_build_number() {
  for p in MonitorControl/Info.plist MonitorControlHelper/Info.plist; do
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$p"
  done
}
trap restore_build_number EXIT

# Xcode 27 no longer builds for macOS 10.14, the upstream deployment target.
xcodebuild -project MonitorControl.xcodeproj -scheme MonitorControl -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$DD" -quiet \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Apple Development" DEVELOPMENT_TEAM="$TEAM" \
  MACOSX_DEPLOYMENT_TARGET=12.0 \
  build

APP="$DD/Build/Products/Release/MonitorControl.app"
codesign --verify --deep --strict "$APP"

killall MonitorControl 2>/dev/null && sleep 1 || true
rm -rf /Applications/MonitorControl.app
ditto "$APP" /Applications/MonitorControl.app
open /Applications/MonitorControl.app
echo "Installed $(defaults read /Applications/MonitorControl.app/Contents/Info.plist CFBundleIdentifier)"
