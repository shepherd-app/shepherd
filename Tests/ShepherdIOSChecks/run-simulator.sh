#!/bin/bash
# Renders iOS screens from fixture data on a simulator, headless, and saves a screenshot of each.
#
#
#   run-simulator.sh -d <udid> -o <dir> [options] <screen>...
#   run-simulator.sh --platform <iphone|ipad|duo> -o <dir> [options] <screen>...
#
#   --platform <p>   the Mac's reusable device for iphone, ipad or duo (scripts/simulator_device.py), shut down after the run;
#                    prints "not run" and exits 0 when no installed runtime has it
#   -d <udid>        another simulator that already exists
#   --set <dir>      custom simulator set for every simctl call (or SHEPHERD_SIMULATOR_SET); with --platform, a device is
#                    created there for the run and deleted after it: only when a run needs a clean device
#   -o <dir>         where the PNGs go: <screen>-<device>-<scheme>[-landscape][-<pose>][-sidebar][-<text size>].png
#   -p <products>    Debug-iphonesimulator products of the 'Shepherd iOS' scheme; built here when absent
#   -a <app>         a fixture app build-fixture-app.sh already made from those products (not with -w)
#   -s <scheme>      light, dark, or both (default both)
#   -r <orientation> portrait (default) or landscape
#   -f <pose>        iPhone Duo only: closed, book or open, held as -r says; the shot is of the display in use.
#                    Poses need SwiftUI 8.0.85 or newer: under an older toolchain the run exits
#                    non-zero and names DEVELOPER_DIR (Duo renders use Xcode 27.1).
#   -t <size>        a Dynamic Type category for simctl ui content_size (e.g. extra-extra-large)
#   -n <label>       the device part of file names (default: the simulator's name)
#   --sidebar        open the iPad sidebar over a portrait thread
#   -w               an app that supports multiple windows, as the shipped app does (the windows-* screens)
#   --list           print the screen names and exit
#
# FIXTURE_WAIT_STEPS=<n> gives each screen n waits of 0.2 s to become ready (default 300, one minute); raise it on a loaded machine.
#
# --platform renders on the newest installed runtime that has the device (scripts/simulator_device.py).
# Builds and the device wait their turn in scripts/machine_queue.py's lanes, one run per device. scripts/verify.py picks screens and runs
# this for a change.
# Screens: any name in Tests/ShepherdIOSChecks/Fixtures (home, thread, question, newthread, …), or "all" (not tail-frames).
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD

device="" out="" products="" app="" schemes="both" orientation="portrait" text_size="" label="" sidebar="" list="" windows=false pose=""
platform="" simctl_set="${SHEPHERD_SIMULATOR_SET:-}"
screens=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        -d) device=$2; shift 2 ;;
        -o) out=$2; shift 2 ;;
        --platform) platform=$2; shift 2 ;;
        --set) simctl_set=$2; shift 2 ;;
        -p) products=$2; shift 2 ;;
        -a) app=$2; shift 2 ;;
        -s) schemes=$2; shift 2 ;;
        -r) orientation=$2; shift 2 ;;
        -f) pose=$2; shift 2 ;;
        -t) text_size=$2; shift 2 ;;
        -n) label=$2; shift 2 ;;
        --sidebar) sidebar=shown; shift ;;
        -w) windows=true; shift ;;
        --list) list=1; shift ;;
        -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
        *) screens+=("$1"); shift ;;
    esac
done
if [[ -n "$list" ]]; then
    grep -ho 'FixtureScreen(name: "[^"]*"' Tests/ShepherdIOSChecks/Fixtures/*.swift | sed 's/.*"\(.*\)"/\1/'
    exit 0
fi
[[ -n "$out" && ${#screens[@]} -gt 0 ]] || { sed -n '2,32p' "$0"; exit 64; }
# Exactly one of -d (a device you own) and --platform (a device the script owns for the run).
if [[ -n "$device" && -n "$platform" ]] || [[ -z "$device" && -z "$platform" ]]; then sed -n '2,32p' "$0"; exit 64; fi
[[ -z "$app" || "$windows" == false ]] || { echo "-a cannot be used with -w"; exit 64; }
case "$platform" in ""|iphone|ipad|duo) ;; *) echo "bad platform $platform (iphone, ipad or duo)"; exit 64 ;; esac
case "$pose" in ""|closed|book|open) ;; *) echo "bad pose $pose (closed, book or open)"; exit 64 ;; esac
fold_check=false
[[ "$windows:$pose:$orientation" == true:open:portrait ]] && fold_check=true
if [[ "${screens[0]}" == all ]]; then
    screens=()
    while IFS= read -r screen; do
        # tail-frames measures and never fails (about 35 s): ask for it by name.
        [[ "$screen" == tail-frames ]] && continue
        if [[ "$screen" != windows-fold || "$fold_check" == true ]]; then screens+=("$screen"); fi
    done < <(grep -ho 'FixtureScreen(name: "[^"]*"' Tests/ShepherdIOSChecks/Fixtures/*.swift | sed 's/.*"\(.*\)"/\1/')
fi
if [[ " ${screens[*]} " == *" windows-fold "* && "$fold_check" != true ]]; then
    echo "windows-fold requires -w -f open -r portrait on iPhone Duo"; exit 64
fi
case "$schemes" in both) schemes=(light dark) ;; light|dark) schemes=("$schemes") ;; *) echo "bad scheme $schemes"; exit 64 ;; esac
simctl=(xcrun simctl)
[[ -n "$simctl_set" ]] && simctl+=(--set "$simctl_set")

work=$(mktemp -d "${TMPDIR:-/tmp}/shepherd-ios-fixture.XXXXXX")
booted_by_us=false
keyboard_kept=false
# Whether iOS puts the on-screen keyboard away once it has seen a hardware key (its default).
minimizes_keyboard() {
    "${simctl[@]}" spawn "$device" defaults write com.apple.keyboard.preferences AutomaticMinimizationEnabled -bool "$1" >/dev/null 2>&1
}
# One trap owns every exit: success, failure and Ctrl-C. It opens with set +e so a failing
# shutdown (e.g. a device that never booted) can never abort the trap before delete and
# the work-dir removal run. --platform with --set owns its device: shut it down and delete it. A -d
# device is yours: shut it down only when this run booted it.
cleanup() {
    set +e
    [[ "$keyboard_kept" == true ]] && minimizes_keyboard true
    if [[ -n "$platform" && -n "$device" ]]; then
        "${simctl[@]}" shutdown "$device" >/dev/null 2>&1
        "${simctl[@]}" delete "$device" >/dev/null 2>&1
    elif [[ "$booted_by_us" == true && -n "$device" ]]; then
        "${simctl[@]}" shutdown "$device" >/dev/null 2>&1
    fi
    rm -rf "$work"
}
trap cleanup EXIT

# Poses drive the hinge through duopose and render fold-aware views, whose code compiles in only
# with SwiftUI 8.0.85 or newer (Xcode 27.1). Refuse early so a pose run never silently renders
# without the fold code. The probe compiles the same canImport check the app uses (Fold.swift).
if [[ -n "$pose" ]]; then
    probe="$work/probe.swift"
    cat > "$probe" <<'EOF'
#if canImport(SwiftUI, _version: 8.0.85)
#else
#error("poses need SwiftUI 8.0.85 or newer (Xcode 27.1)")
#endif
EOF
    sdk_path=$(xcrun --sdk iphonesimulator --show-sdk-path)
    sdk_version=$(xcrun --sdk iphonesimulator --show-sdk-version 2>/dev/null || true)
    [[ -n "$sdk_version" ]] || sdk_version=$(basename "$sdk_path" .sdk | grep -o '[0-9.]*$' || true)
    if [[ -z "$sdk_version" ]] || ! xcrun --sdk iphonesimulator swiftc -sdk "$sdk_path" \
        -target "arm64-apple-ios${sdk_version}-simulator" -typecheck "$probe" 2>"$probe.log"; then
        swiftui_version=$(grep -o 'user-module-version [^ ]*' \
            "$sdk_path/System/Library/Frameworks/SwiftUI.framework/Modules/SwiftUI.swiftmodule/"*.swiftinterface \
            2>/dev/null | head -1 | awk '{print $2}' || true)
        echo "pose runs (-f) need SwiftUI 8.0.85 or newer; the active toolchain has SwiftUI ${swiftui_version:-unknown}." >&2
        echo "Set DEVELOPER_DIR to an Xcode 27.1 or newer toolchain (now DEVELOPER_DIR=${DEVELOPER_DIR:-$(xcode-select -p)})." >&2
        exit 69 # EX_UNAVAILABLE: the toolchain cannot render poses
    fi
fi
mkdir -p "$out"
out=$(cd "$out" && pwd)

# --platform alone reuses one device per platform: a new simulator's first boot is its most expensive.
if [[ -n "$platform" && -z "$simctl_set" ]]; then
    if ! device=$(python3 scripts/simulator_device.py ensure "$platform" 2>"$work/create.log"); then
        echo "not run: $platform ($(tail -1 "$work/create.log"))"
        exit 0
    fi
    [[ -n "$label" ]] || label=$platform
    platform="" # not this run's to delete
fi

# --platform with --set owns its device: create it in the custom set; the EXIT trap shuts it down
# and deletes it, so success, failure and Ctrl-C leave no new booted devices behind.
if [[ -n "$platform" ]]; then
    mkdir -p "$simctl_set"
    if ! read -r device_type runtime < <(python3 scripts/simulator_device.py pick "$platform" 2>"$work/create.log") ||
       ! device=$("${simctl[@]}" create "Shepherd $platform" "$device_type" "$runtime" 2>"$work/create.log"); then
        reason=$(tail -1 "$work/create.log")
        echo "not run: $platform (${reason:-the device could not be created})"
        exit 0
    fi
fi

name=$("${simctl[@]}" list devices -j | python3 -c "import json,sys; d=json.load(sys.stdin)['devices']; print(next((x['name'] for v in d.values() for x in v if x['udid']=='$device'), ''))")
[[ -n "$name" ]] || { echo "no simulator $device"; exit 66; }
[[ -n "$label" ]] || label=$(echo "$name" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9]\{1,\}/-/g; s/^-//; s/-$//')

if [[ -z "$products" ]]; then
    derived=${SHEPHERD_IOS_DERIVED_DATA:-$root/.build/ios-dd} # never shared: another checkout would link or test this one's code
    echo "Building Shepherd iOS into $derived"
    # The simulator runs arm64 only here; without ARCHS a generic destination also compiles everything for Intel.
    python3 scripts/machine_queue.py run build -- xcodebuild -project Shepherd.xcodeproj -scheme 'Shepherd iOS' -destination 'generic/platform=iOS Simulator' \
        -derivedDataPath "$derived" -clonedSourcePackagesDirPath .build -skipPackagePluginValidation -skipMacroValidation \
        -onlyUsePackageVersionsFromResolvedFile -jobs 4 ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build -quiet
    products="$derived/Build/Products/Debug-iphonesimulator"
fi

# The fixture app: the production views and stores, with the fixture entry point and hosts.
if [[ -z "$app" ]]; then
app="$work/ShepherdFixture.app"
# Kept in .build between runs and made again only when it would come out different. This run installs a copy of its own (an APFS
# clone), so another run from this checkout can replace the kept one meanwhile; lockf keeps two from making it at once.
kept="$root/.build/fixture-app/$([[ "$windows" == true ]] && echo windows || echo plain)/ShepherdFixture.app"
mkdir -p "$(dirname "$kept")"
python3 scripts/machine_queue.py run build -- /usr/bin/lockf -k "$(dirname "$kept")/lock" bash -c 'set -e; bash "$1" "$2" "$3" "$4"; /bin/cp -cR "$3" "$5"' _ \
    "$root/Tests/ShepherdIOSChecks/build-fixture-app.sh" "$products" "$kept" "$windows" "$app"
fi

# iPhone Duo's poses: SpringBoard's display tool sweeps the hinge as Device Hub does (DuoPose/).
# Closed shows the outer display (screen 1), book and open the inner one (screen 3).
if [[ -n "$pose" ]]; then
    xcrun --sdk iphonesimulator clang -fobjc-arc -target arm64-apple-ios27.0-simulator -framework Foundation \
        Tests/ShepherdIOSChecks/DuoPose/duopose.m -o "$work/duopose" \
        -Wl,-sectcreate,__TEXT,__entitlements,Tests/ShepherdIOSChecks/DuoPose/duopose.entitlements
    codesign --force --sign - "$work/duopose" >/dev/null 2>&1
    [[ "$orientation" == landscape ]] && device_orientation=landscapeLeft || device_orientation=portrait
    [[ "$pose" == closed ]] && display=1 || display=3
fi

# One run per device, from here until this script exits. A device of your own (-d) takes every device's lane.
case "$name" in
    "Shepherd Verify "*) lane_device=${name#Shepherd Verify } ;;
    *) lane_device=$platform ;; # --set's device; empty with -d
esac
lanes=$(python3 scripts/machine_queue.py take "run-simulator.sh ${screens[*]}" $lane_device)
eval "$lanes"

state=$("${simctl[@]}" list devices -j | python3 -c "import json,sys; d=json.load(sys.stdin)['devices']; print(next((x.get('state','') for v in d.values() for x in v if x['udid']=='$device'), ''))")
[[ "$state" == Booted ]] || booted_by_us=true
# On a busy machine a boot can fail outright ("launchd failed to respond"): ask again before calling it a failure.
for attempt in 1 2 3; do
    "${simctl[@]}" bootstatus "$device" -b >"$work/boot.log" 2>&1 && break
    echo "boot failed (attempt $attempt): $(tail -1 "$work/boot.log")"
    [[ $attempt -lt 3 ]] || exit 1
    "${simctl[@]}" shutdown "$device" >/dev/null 2>&1 || true
    sleep 20
done
# The device remembers a hardware key that any earlier run typed, and from then on no field raises the on-screen keyboard: keep it for
# this run. The UI flows count on the default, so it is put back on exit.
keyboard_kept=true
minimizes_keyboard false || echo "the on-screen keyboard may stay away: its setting could not be changed"
if [[ -n "$pose" ]]; then
    parse_status=0
    "${simctl[@]}" spawn "$device" "$work/duopose" -position=invalid >"$work/invalid-pose.log" 2>&1 || parse_status=$?
    [[ $parse_status -eq 64 ]] || { echo "FAIL: duopose must reject invalid arguments with exit 64"; exit 1; }
    # Posed before the app starts, as someone opens the phone and then the app.
    "${simctl[@]}" spawn "$device" "$work/duopose" -position="$pose" -deviceOrientation="$device_orientation" -duration=0 -wait
    sleep 2
fi
[[ -n "$text_size" ]] && "${simctl[@]}" ui "$device" content_size "$text_size"

status=0
# Under the Xcode 27 beta `simctl launch --console` captured nothing here (and neither did
# `--stdout=<file>`), while a pty console delivers each marker as printed. A pty ends lines
# with CRLF, so the carriage returns are stripped before the log is matched.
cr=$(printf '\r')
# A posed Duo turns the app itself; only a plain device asks the fixture to turn its window.
fixture_orientation=$orientation
[[ -n "$pose" ]] && fixture_orientation=portrait
pose_requests=0
for screen in "${screens[@]}"; do
    for scheme in "${schemes[@]}"; do
        suffix="$scheme"
        [[ "$orientation" == landscape ]] && suffix+="-landscape"
        [[ -n "$pose" ]] && suffix+="-$pose"
        [[ -n "$sidebar" ]] && suffix+="-sidebar"
        [[ -n "$text_size" ]] && suffix+="-$text_size"
        shot="$out/$screen-$label-$suffix.png"
        log="$work/$screen-$scheme.log"
        # Every case starts with fresh fixture scenes. Duo rejects UIKit's iPad-only scene
        # destruction request, so a window from the previous case must not be restored.
        "${simctl[@]}" terminate "$device" com.shepherd.ios-fixture >/dev/null 2>&1 || true
        # FIXTURE_KEEP_DATA=1 keeps the app's container (its caches) from the last run, to measure a second open.
        [[ -n "${FIXTURE_KEEP_DATA:-}" ]] || "${simctl[@]}" uninstall "$device" com.shepherd.ios-fixture >/dev/null 2>&1 || true
        "${simctl[@]}" install "$device" "$app"
        "${simctl[@]}" ui "$device" appearance "$scheme"
        # A screen that folds or turns the Duo leaves it that way: pose it again for the next one.
        if [[ $pose_requests -gt 0 ]]; then
            "${simctl[@]}" spawn "$device" "$work/duopose" -position="$pose" -deviceOrientation="$device_orientation" -duration=0 -wait
            sleep 2
        fi
        # An app that printed nothing never started, which a busy machine does now and then: launch it once more.
        # A screen that fails says so, and one that dies at launch dies twice.
        for launch in 1 2; do
        SIMCTL_CHILD_FIXTURE_SCREEN="$screen" SIMCTL_CHILD_FIXTURE_SCHEME="$scheme" \
        SIMCTL_CHILD_FIXTURE_ORIENTATION="$fixture_orientation" SIMCTL_CHILD_FIXTURE_SIDEBAR="$sidebar" \
        SIMCTL_CHILD_FIXTURE_FRAME_WIDTH="${FIXTURE_FRAME_WIDTH:-}" SIMCTL_CHILD_FIXTURE_FRAME_EDGE="${FIXTURE_FRAME_EDGE:-}" \
        SIMCTL_CHILD_FIXTURE_SCROLL_LEDGER="${FIXTURE_SCROLL_LEDGER:-}" \
        SIMCTL_CHILD_FIXTURE_SCROLL_PAGING="${FIXTURE_SCROLL_PAGING:-}" \
        SIMCTL_CHILD_FIXTURE_SCROLL_ANCHOR_OFF="${FIXTURE_SCROLL_ANCHOR_OFF:-}" \
            "${simctl[@]}" launch --console-pty --terminate-running-process "$device" com.shepherd.ios-fixture 2>&1 | sed -l "s/$cr\$//" >"$log" &
        console=$!
        pose_requests=0
        for _ in $(seq 1 "${FIXTURE_WAIT_STEPS:-300}"); do
            # A real-scene regression waits at each hinge checkpoint, then verifies navigation
            # and fresh rendering after the system has moved the windows between displays.
            requests=$(grep -c '^FIXTURE POSE ' "$log" 2>/dev/null || true)
            if [[ ${requests:-0} -gt $pose_requests && -n "$pose" ]]; then
                # "FIXTURE POSE <pose> [device orientation]": the run's own orientation unless the screen turns the device.
                read -r _ _ requested turned < <(grep '^FIXTURE POSE ' "$log" | tail -1) || true
                case "$requested" in closed|book|open)
                    "${simctl[@]}" spawn "$device" "$work/duopose" -position="$requested" -deviceOrientation="${turned:-$device_orientation}" -duration=1 -wait
                    ;; esac
                pose_requests=$requests
            fi
            grep -q "^FIXTURE \(READY\|FAILED\|CHECK FAILED\|MUTATION\)" "$log" 2>/dev/null && break
            sleep 0.2
        done
        [[ -s "$log" || $launch -eq 2 ]] && break
        echo "$screen ($scheme): the app did not start; launching it again"
        "${simctl[@]}" terminate "$device" com.shepherd.ios-fixture >/dev/null 2>&1 || true
        kill "$console" 2>/dev/null || true; wait "$console" 2>/dev/null || true
        done
        if grep -q "^FIXTURE READY $screen$" "$log" 2>/dev/null &&
           ! grep -q "^FIXTURE \(FAILED\|CHECK FAILED\|MUTATION\)" "$log" 2>/dev/null; then
            if [[ -n "$pose" ]]; then
                # The device turns the app itself (no FIXTURE_ORIENTATION), and a display shoots
                # the way it is seen.
                "${simctl[@]}" io "$device" screenshot --display="$display" "$shot" >/dev/null 2>&1
            else
                "${simctl[@]}" io "$device" screenshot "$shot" >/dev/null 2>&1
                # The framebuffer stays portrait; turn a landscape shot the way it is seen.
                [[ "$orientation" == landscape ]] && sips -r 270 "$shot" >/dev/null
            fi
            echo "$shot"
        else
            echo "FAIL: $screen ($scheme) never became ready"
            if [[ -s "$log" ]]; then tail -20 "$log"; else echo "(the app printed nothing to its console: it did not start, or its output was not captured)"; fi
            status=1
        fi
        # Whether the window offers a new window (iPhone Duo: only open and upright).
        [[ -n "$pose" ]] && { grep "^FIXTURE WINDOWS AVAILABLE" "$log" | tail -1 | sed "s/^/$screen ($scheme): /" || true; }
        # A screen that measures what it shows prints "FIXTURE CHECK ok|FAILED: …".
        grep "^FIXTURE CHECK" "$log" 2>/dev/null | sed "s/^/$screen ($scheme): /" || true
        if [[ "$screen" == tail-frames && "${FIXTURE_SCROLL_LEDGER:-}" == 1 ]]; then
            container=$("${simctl[@]}" get_app_container "$device" com.shepherd.ios-fixture data)
            if [[ -f "$container/tmp/scroll-frames.json" ]]; then
                cp "$container/tmp/scroll-frames.json" "$out/$screen-$label-$suffix-scroll-frames.json"
            fi
        fi
        if grep -q "^FIXTURE CHECK FAILED" "$log" 2>/dev/null; then status=1; fi
        if grep -q "^FIXTURE MUTATION" "$log" 2>/dev/null; then
            echo "FAIL: $screen ($scheme) asked a host to change something:"; grep "^FIXTURE MUTATION" "$log"; status=1
        fi
        "${simctl[@]}" terminate "$device" com.shepherd.ios-fixture >/dev/null 2>&1 || true
        wait "$console" 2>/dev/null || true
    done
done
[[ -n "$text_size" ]] && "${simctl[@]}" ui "$device" content_size large
exit $status
