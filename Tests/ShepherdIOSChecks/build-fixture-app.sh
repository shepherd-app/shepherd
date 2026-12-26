#!/bin/bash
# Compiles the fixture app (the shipped iOS views and stores with the fixture entry point and hosts) from
# Debug-iphonesimulator products of the 'Shepherd iOS' scheme, and ad-hoc signs it.
#
#   build-fixture-app.sh <products> <ShepherdFixture.app> [windows]
#
# "windows" makes an app that supports multiple windows, as the shipped app does. Used by run-simulator.sh,
# run-ui-flows.sh and verify.py. An app that is already there stays when everything it was made from is unchanged:
# <ShepherdFixture.app>.made-from says what that was.
set -euo pipefail
cd "$(dirname "$0")/../.."
products=$1 app=$2 windows=${3:-false}
[[ "$windows" == windows ]] && windows=true
# The fixture app: the production views and stores, with the fixture entry point and hosts.
[[ "$app" == *.app && ! -L "$app" ]] && { [[ ! -e "$app" ]] || grep -qs com.shepherd.ios-fixture "$app/Info.plist"; } || { echo "not replacing $app: not an earlier fixture app" >&2; exit 64; }
# FluidAudio's C wrappers (ShepherdSpeech's dependency) are clang modules its Swift module names: their headers come from
# the package checkout: beside the products when they were built elsewhere, else this worktree's own.
checkouts="$products/../../../SourcePackages/checkouts/FluidAudio/Sources"
[[ -d "$checkouts" ]] || checkouts=.build/checkouts/FluidAudio/Sources
wrappers=() headers=()
for wrapper in MachTaskSelfWrapper FastClusterWrapper; do
    if [[ -d "$checkouts/$wrapper/include" ]]; then headers+=("$checkouts/$wrapper/include"); wrappers+=(-I "$checkouts/$wrapper/include"); fi
done
sources=()
while IFS= read -r file; do sources+=("$file"); done < <(find App/iOS App/Glance App/NotificationContent App/FilesShared -name '*.swift' ! -path 'App/NotificationContent/NotificationViewController.swift' ! -path 'App/iOS/App/ShepherdIOSApp.swift' | sort)
sources+=(Sources/ShepherdApp/Thread/ComposerMentions.swift Tests/ShepherdIOSChecks/ThreadSimulatorFixture.swift Tests/ShepherdIOSChecks/FixtureHost.swift
    Tests/ShepherdIOSChecks/Fixtures/*.swift Tests/ShepherdTestSupport/MarkdownFixtures.swift)

# Sources by content (a branch switch touches files it does not change), products by size and time.
made_from() {
    echo "$products $windows ${DEVELOPER_DIR:-}"
    xcrun --sdk iphonesimulator swiftc --version 2>&1
    xcrun --sdk iphonesimulator --show-sdk-path
    shasum -a 256 Tests/ShepherdIOSChecks/build-fixture-app.sh "${sources[@]}"
    find App/iOS/Assets.xcassets -type f -print0 | sort -z | xargs -0 shasum -a 256
    find "$products" ${headers[@]+"${headers[@]}"} -type f ! -path '*.app/*' ! -path '*.appex/*' -print0 | sort -z | xargs -0 /usr/bin/stat -f '%N %z %Fm'
}
record="$app.made-from"
now=$(made_from | shasum -a 256)
if [[ -x "$app/ShepherdFixture" && -f "$record" && "$(cat "$record")" == "$now" ]]; then
    echo "The fixture app is up to date: $app"
    exit 0
fi
rm -rf "$app"
rm -f "$record"
mkdir -p "$app"
cat > "$app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.shepherd.ios-fixture</string>
<key>CFBundleExecutable</key><string>ShepherdFixture</string>
<key>CFBundleName</key><string>Shepherd Fixture</string>
<key>CFBundleShortVersionString</key><string>0.0.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>MinimumOSVersion</key><string>27.0</string>
<key>UILaunchScreen</key><dict><key>UIColorName</key><string>LaunchBackground</string></dict>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>UIRequiresFullScreen</key><FULL_SCREEN/>
<key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><MULTIPLE_WINDOWS/></dict>
<key>UISupportedInterfaceOrientations</key><array><string>UIInterfaceOrientationPortrait</string><string>UIInterfaceOrientationLandscapeLeft</string><string>UIInterfaceOrientationLandscapeRight</string></array>
<key>UISupportedInterfaceOrientations~ipad</key><array><string>UIInterfaceOrientationPortrait</string><string>UIInterfaceOrientationPortraitUpsideDown</string><string>UIInterfaceOrientationLandscapeLeft</string><string>UIInterfaceOrientationLandscapeRight</string></array>
</dict></plist>
PLIST
full_screen=true; if [[ "$windows" == true ]]; then full_screen=false; fi
/usr/bin/sed -i '' -e "s|<MULTIPLE_WINDOWS/>|<$windows/>|" -e "s|<FULL_SCREEN/>|<$full_screen/>|" "$app/Info.plist"
xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -target arm64-apple-ios27.0-simulator -swift-version 5 \
    -j 4 -Onone -D DEBUG -I "$products" "${wrappers[@]}" \
    "$products/ShepherdCore.o" "$products/ShepherdProtocol.o" "$products/ShepherdRemote.o" "$products/ShepherdSidebar.o" "$products/ShepherdViews.o" "$products/ShepherdUI.o" \
    "$products/SwiftTerm.o" "$products/DesignSurfaceKit.o" \
    "$products/ShepherdSpeech.o" "$products/FluidAudio.o" "$products/FastClusterWrapper.o" "$products/MachTaskSelfWrapper.o" -lc++ \
    "${sources[@]}" \
    -o "$app/ShepherdFixture"
cp -R "$products/ShepherdUI_ShepherdUI.bundle" "$app/"
if [[ -d "$products/SwiftTerm_SwiftTerm.bundle" ]]; then cp -R "$products/SwiftTerm_SwiftTerm.bundle" "$app/"; fi
# The board renderer's runtime (Bundle.module), for the Design tool's screens.
for bundle in "$products"/*_DesignSurfaceKit.bundle; do [[ -d "$bundle" ]] && cp -R "$bundle" "$app/"; done
# The shipped app's launch screen colour (App/iOS/Assets.xcassets), so a recording sees the same hand-off from launch screen to first frame.
xcrun actool App/iOS/Assets.xcassets --compile "$app" --platform iphonesimulator --minimum-deployment-target 27.0 \
    --target-device iphone --target-device ipad --output-format human-readable-text --output-partial-info-plist /dev/null >/dev/null 2>&1 || true
codesign --force --sign - "$app" >/dev/null 2>&1
# An edit made while it compiled may have missed the compiler, so that app is made again next time.
if [[ "$(made_from | shasum -a 256)" == "$now" ]]; then echo "$now" > "$record"; fi
