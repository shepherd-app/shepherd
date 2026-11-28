#!/bin/bash
# Renders every fixture screen the board audit needs (light), one simulator at a time, into <out>/<pose>/.
#
#   board-audit-render.sh -p <Debug-iphonesimulator products> -o <out> [pose ...]
#
# poses: iphone ipad ipad-portrait ipad-portrait-sidebar duo-closed duo-open duo-book duo-laptop (default: all).
# Devices are made in a private simulator set and deleted afterwards, matching the boards' point sizes:
# iPhone 17e 390x844, iPad Air 11" 1180x820, iPhone Duo. Needs DEVELOPER_DIR for Xcode 27.1.
set -euo pipefail
cd "$(dirname "$0")/../../.."
here=Tests/ShepherdIOSChecks/Proof
products="" out=""
while [[ $# -gt 0 ]]; do case "$1" in -p) products=$2; shift 2 ;; -o) out=$2; shift 2 ;; *) break ;; esac; done
[[ -n "$products" && -n "$out" ]] || { sed -n '2,9p' "$0"; exit 64; }
poses=("$@"); [[ ${#poses[@]} -gt 0 ]] || poses=(iphone ipad ipad-portrait ipad-portrait-sidebar duo-closed duo-open duo-book duo-laptop)
set_dir=${SHEPHERD_SIMULATOR_SET:-/tmp/shp-audit-sims}
mkdir -p "$set_dir" "$out"
sim=(xcrun simctl --set "$set_dir")
# The fixture app is compiled once (it is the slow part) and installed by every run.
export SHEPHERD_FIXTURE_APP=${SHEPHERD_FIXTURE_APP:-/tmp/shp-audit-fixture.app}
[[ -d "$SHEPHERD_FIXTURE_APP" ]] || bash Tests/ShepherdIOSChecks/build-fixture-app.sh "$products" "$SHEPHERD_FIXTURE_APP" false

for pose in "${poses[@]}"; do
    screens=$(python3 -c "
import json,sys
m=json.load(open('$here/board-audit-map.json'))['boards']
s=[]
for b,(p,c,_) in m.items():
    if p=='$pose':
        for x in c.split():
            if x not in s: s.append(x)
print(' '.join(s))")
    # Screens already rendered stay (delete the PNG to render it again).
    todo=""
    for screen in $screens; do compgen -G "$out/$pose/$screen-audit-light*.png" >/dev/null || todo+="$screen "; done
    screens=${todo% }
    [[ -n "$screens" ]] || continue
    case "$pose" in
        iphone) type=iPhone-17e; rt=iOS-27-0; args=() ;;
        ipad) type=iPad-Air-11-inch-M4; rt=iOS-27-0; args=(-r landscape) ;;
        ipad-portrait) type=iPad-Air-11-inch-M4; rt=iOS-27-0; args=() ;;
        ipad-portrait-sidebar) type=iPad-Air-11-inch-M4; rt=iOS-27-0; args=(--sidebar) ;;
        duo-closed) type=iPhone-Duo; rt=iOS-27-1; args=(-f closed) ;;
        duo-open) type=iPhone-Duo; rt=iOS-27-1; args=(-f open -r landscape) ;;
        duo-book) type=iPhone-Duo; rt=iOS-27-1; args=(-f book -r landscape) ;;
        duo-laptop) type=iPhone-Duo; rt=iOS-27-1; args=(-f book) ;;
    esac
    udid=$("${sim[@]}" create "audit-$pose" "com.apple.CoreSimulator.SimDeviceType.$type" "com.apple.CoreSimulator.SimRuntime.$rt")
    echo "== $pose ($udid): $screens"
    # A loaded machine often fails the first boots (launchd_sim could not bind): try again.
    booted=false
    for try in 1 2 3 4 5 6; do
        if "${sim[@]}" boot "$udid" 2>/dev/null && "${sim[@]}" bootstatus "$udid" -b >/dev/null 2>&1; then booted=true; break; fi
        "${sim[@]}" shutdown "$udid" >/dev/null 2>&1 || true; sleep 20
    done
    $booted || { echo "not run: $pose (the simulator would not boot)"; "${sim[@]}" delete "$udid" >/dev/null 2>&1 || true; continue; }
    "${sim[@]}" status_bar "$udid" override --time "9:41" --batteryState charged --batteryLevel 100 --cellularMode active --cellularBars 4 >/dev/null 2>&1 || true
    # shellcheck disable=SC2086
    SHEPHERD_SIMULATOR_SET="$set_dir" FIXTURE_WAIT_STEPS=${FIXTURE_WAIT_STEPS:-600} \
        bash Tests/ShepherdIOSChecks/run-simulator.sh -d "$udid" --set "$set_dir" -p "$products" -s light -n audit -o "$out/$pose" ${args[@]+"${args[@]}"} $screens || echo "some $pose screens failed"
    "${sim[@]}" shutdown "$udid" >/dev/null 2>&1 || true
    "${sim[@]}" delete "$udid" >/dev/null 2>&1 || true
done
