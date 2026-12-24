#!/bin/bash
# Drives the fixture app with real taps (XCUITest: Tests/ShepherdIOSChecks/UIFlows) while recording the screen, then checks
# the recording frame by frame for layout shift, blinks, blank frames and dropped frames (FlowAnalysis/analyze-flow.swift).
# The still fixture renders (run-simulator.sh) cannot see motion; this can.
#
#   run-ui-flows.sh [options]
#
#   -c <config>      one or more of duo-open, duo-book, duo-closed, ipad-landscape, ipad-portrait, iphone
#                    (comma separated; default: all but iphone)
#   -s <scheme>      light, dark or both (default both)
#   -f <flows>       comma separated test names from UIFlows/*Flows.swift, without "test": LaunchThread, LaunchThreadFirstTime, LaunchHome,
#                    TapOpenThread, SidePaneToggle, PaneToggleUntouched, PaneTabs, PaneTabsUntouched, Sidebar, Scroll, ComposerMenus,
#                    or "all" (default: LaunchThread, TapOpenThread, SidePaneToggle, PaneToggleUntouched, PaneTabs, Sidebar). Another class:
#                    Class/Name, as NavigationFlows/PoseThread (UIFlows/NavigationFlows.swift: SidebarRepeat, SidebarRepeatHome, Destinations,
#                    ThreadPushPop, ThreadSwitch, WindowWidths, Rotation, PoseThread, PoseThreadScrolled, PoseHome, PoseSidePane, FullReview, ...)
#   -p <products>    Debug-iphonesimulator products of the 'Shepherd iOS' scheme; built here when absent
#   -a <app>         a fixture app build-fixture-app.sh already made from those products
#   -o <dir>         where recordings, event logs, reports and contact sheets go (default: a fresh folder under $TMPDIR)
#   -D <1|3>         the Duo display to record (default: the pose it starts in: closed 1, else 3); a flow that changes the pose is run once per
#                    display, as one recording runs per device, and analyzes the steps that end on that display
#   -d <udid>        use this simulator (only with one -c config); default: the Mac's reusable device for each platform
#                    (scripts/simulator_device.py); not run when no installed runtime has it. Shut down afterwards when this run booted it
#   --report         print findings but exit 0
#
# Needs Xcode 27.1 or newer (DEVELOPER_DIR=…): the iPhone Duo simulator and its poses are in its runtimes. Builds and the devices wait
# their turn in scripts/machine_queue.py's lanes, one run per device; scripts/verify.py picks flows and runs this for a change. Exit 1 when
# any flow has a finding.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD

force_display="" configs="duo-open,duo-book,duo-closed,ipad-landscape,ipad-portrait" schemes=both flows="" products="" out="" udid="" app="" report=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        -c) configs=$2; shift 2 ;;
        -s) schemes=$2; shift 2 ;;
        -f) flows=$2; shift 2 ;;
        -p) products=$2; shift 2 ;;
        -a) app=$2; shift 2 ;;
        -o) out=$2; shift 2 ;;
        -d) udid=$2; shift 2 ;;
        -D) force_display=$2; shift 2 ;;
        --report) report=true; shift ;;
        -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
        *) sed -n '2,28p' "$0"; exit 64 ;;
    esac
done
case "$schemes" in both) schemes=(light dark) ;; light|dark) schemes=("$schemes") ;; *) echo "bad scheme $schemes"; exit 64 ;; esac
IFS=, read -r -a configs <<<"$configs"
[[ -z "$udid" || ${#configs[@]} -eq 1 ]] || { echo "-d needs exactly one -c config"; exit 64; }
[[ -n "$out" ]] || out=$(mktemp -d "${TMPDIR:-/tmp}/shepherd-ui-flows.XXXXXX")
mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/shepherd-ui-flows-work.XXXXXX")
derived=${SHEPHERD_UI_FLOWS_DERIVED_DATA:-$root/.build/ui-flows-dd}

declare -a booted_here=()
recorder="" recorder2="" poser=""
cleanup() {
    set +e
    [[ -n "$poser" ]] && kill "$poser" 2>/dev/null
    [[ -n "$recorder2" ]] && kill -INT "$recorder2" 2>/dev/null
    [[ -n "$recorder" ]] && kill -INT "$recorder" 2>/dev/null
    for device in ${booted_here[@]+"${booted_here[@]}"}; do xcrun simctl shutdown "$device" >/dev/null 2>&1; done
    rm -rf "$work"
}
trap cleanup EXIT

if [[ -z "$products" ]]; then
    ios_derived=${SHEPHERD_IOS_DERIVED_DATA:-$root/.build/ios-dd}
    echo "Building Shepherd iOS into $ios_derived"
    python3 scripts/machine_queue.py run build -- xcodebuild -project Shepherd.xcodeproj -scheme 'Shepherd iOS' -destination 'generic/platform=iOS Simulator' \
        -derivedDataPath "$ios_derived" -clonedSourcePackagesDirPath .build -skipPackagePluginValidation -skipMacroValidation \
        -onlyUsePackageVersionsFromResolvedFile -jobs 4 ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build -quiet
    products="$ios_derived/Build/Products/Debug-iphonesimulator"
fi

echo "Building the fixture app and the UI flows"
# The fixture app is kept in the derived data folder and rebuilt only when the app's or the fixtures' sources are newer than it.
fixture_app=${app:-$derived/ShepherdFixture.app}
if [[ -z "$app" ]] && [[ ! -d "$fixture_app" || -n "$(find App/iOS Sources Packages/ShepherdUI Tests/ShepherdIOSChecks -name '*.swift' -not -path '*/UIFlows/*' -newer "$fixture_app/ShepherdFixture" 2>/dev/null | head -1)" ]]; then
    python3 scripts/machine_queue.py run build -- bash -c 'log=$1; shift; exec "$@" >"$log" 2>&1' _ "$work/fixture-build.log" \
        bash Tests/ShepherdIOSChecks/build-fixture-app.sh "$products" "$work/ShepherdFixture.app" \
        || { tail -30 "$work/fixture-build.log"; exit 1; }
    rm -rf "$fixture_app"; mkdir -p "$derived"; cp -R "$work/ShepherdFixture.app" "$fixture_app"
fi
# Only the build's output goes to its log: the queue's "Waiting for" line must reach verify.py, which holds its deadline while it shows.
python3 scripts/machine_queue.py run build -- bash -c 'log=$1; shift; exec "$@" >"$log" 2>&1' _ "$work/flows-build.log" \
    xcodebuild build-for-testing -project Shepherd.xcodeproj -scheme "Shepherd UI Flows" \
    -destination 'generic/platform=iOS Simulator' -jobs 4 -derivedDataPath "$derived" -clonedSourcePackagesDirPath .build ARCHS=arm64 CODE_SIGNING_ALLOWED=NO \
    || { grep -E "error:" "$work/flows-build.log" | head -20; exit 1; }

# The analyzer, compiled once per change.
analyzer="$derived/analyze-flow"
if [[ ! -x "$analyzer" || Tests/ShepherdIOSChecks/FlowAnalysis/analyze-flow.swift -nt "$analyzer" ]]; then
    swiftc -O -swift-version 5 Tests/ShepherdIOSChecks/FlowAnalysis/analyze-flow.swift -o "$analyzer" 2>"$work/analyzer-build.log" \
        || { grep error: "$work/analyzer-build.log" | head; exit 1; }
fi

# iPhone Duo's poses are driven as run-simulator.sh does: SpringBoard's display tool sweeps the hinge (DuoPose/).
xcrun --sdk iphonesimulator clang -fobjc-arc -target arm64-apple-ios27.0-simulator -framework Foundation \
    Tests/ShepherdIOSChecks/DuoPose/duopose.m -o "$work/duopose" \
    -Wl,-sectcreate,__TEXT,__entitlements,Tests/ShepherdIOSChecks/DuoPose/duopose.entitlements
codesign --force --sign - "$work/duopose" >/dev/null 2>&1

only=()
[[ -n "$flows" ]] || flows=LaunchThread,TapOpenThread,SidePaneToggle,PaneToggleUntouched,PaneTabs,Sidebar
if [[ "$flows" != all ]]; then
    IFS=, read -r -a names <<<"$flows"
    # "Class/Name" picks a test of a named class (NavigationFlows/Sidebar); a bare name is found in the UIFlows file that declares it.
    for name in "${names[@]}"; do
        if [[ "$name" == */* ]]; then only+=("-only-testing:ShepherdUIFlows/${name%%/*}/test${name#*/}"); continue; fi
        class=$(grep -l "func test$name(" Tests/ShepherdIOSChecks/UIFlows/*Flows.swift | head -1 | xargs -n1 basename | sed 's/\.swift$//' || true)
        only+=("-only-testing:ShepherdUIFlows/${class:-ThreadFlows}/test$name")
    done
fi

device_for() { # platform → udid: the reusable device
    local platform=$1
    if [[ -n "$udid" ]]; then echo "$udid"; return 0; fi
    python3 scripts/simulator_device.py ensure "$platform" 2>"$work/create.log"
}

# A flow changes the Duo's pose mid-run by writing "<closed|book|open> <seconds>" to <run>/pose-request (it cannot spawn duopose from
# inside the simulator); this loop sweeps the hinge and answers with "<start> <end>" (wall clock) in <run>/pose-done.
pose_watch() { # run directory, device
    while :; do
        if [[ -f "$1/pose-request" ]]; then
            read -r position seconds <"$1/pose-request" || true; rm -f "$1/pose-request"
            began=$(python3 -c "import time; print(time.time())")
            # SpringBoard sometimes cancels a swap ("Operation canceled", NSPOSIXErrorDomain 89) on a loaded machine: ask again.
            for _ in 1 2 3; do
                xcrun simctl spawn "$2" "$work/duopose" -position="$position" -deviceOrientation=portrait -duration="${seconds:-1}" -wait >"$1/pose.log" 2>&1 && break
                sleep 1
            done
            finished=$(python3 -c "import time; print(time.time())")
            echo "$began $finished" >"$1/pose-done.tmp"; mv "$1/pose-done.tmp" "$1/pose-done"
        fi
        sleep 0.05
    done
}

# One run per device, from here until this script exits: each platform's lane, or every lane for a device of your own (-d).
lane_devices=$(printf '%s\n' "${configs[@]%%-*}" | sort -u)
[[ -z "$udid" ]] || lane_devices=""
lanes=$(python3 scripts/machine_queue.py take "run-ui-flows.sh ${configs[*]}" $lane_devices)
eval "$lanes"

status=0
summary=()
for config in "${configs[@]}"; do
    platform=${config%%-*}
    variant=${config#*-}; [[ "$variant" == "$config" ]] && variant=""
    if ! device=$(device_for "$platform"); then
        echo "not run: $config ($(tail -1 "$work/create.log"))"
        summary+=("$config: not run")
        continue
    fi
    state=$(xcrun simctl list devices -j | python3 -c "import json,sys; d=json.load(sys.stdin)['devices']; print(next((x.get('state','') for v in d.values() for x in v if x['udid']=='$device'), ''))")
    if [[ "$state" != Booted ]]; then booted_here+=("$device"); fi
    # One simulator at a time: the run's other devices are shut down before this one boots.
    for other in ${booted_here[@]+"${booted_here[@]}"}; do [[ "$other" == "$device" ]] || xcrun simctl shutdown "$other" >/dev/null 2>&1 || true; done
    booted=false
    for attempt in 1 2 3; do
        # A busy machine can take minutes to boot a simulator: wait up to 10, then try again.
        if [[ "$state" != Booted ]]; then xcrun simctl boot "$device" >/dev/null 2>&1 || true; fi
        xcrun simctl bootstatus "$device" -b >/dev/null 2>&1 &
        waiting=$!
        for _ in $(seq 1 120); do kill -0 "$waiting" 2>/dev/null || break; sleep 5; done
        if kill -0 "$waiting" 2>/dev/null; then kill "$waiting" 2>/dev/null; else wait "$waiting" && { booted=true; break; }; fi
        echo "boot of $config failed (attempt $attempt)"; xcrun simctl shutdown "$device" >/dev/null 2>&1 || true; state=""; sleep 20
    done
    if [[ "$booted" != true ]]; then echo "not run: $config (the simulator would not boot)"; summary+=("$config: not run (would not boot)"); status=1; continue; fi
    xcrun simctl install "$device" "$fixture_app"
    display=""
    orientation=portrait
    if [[ "$platform" == duo ]]; then
        # Posed before the app starts, as someone opens the phone and then the app. Closed shows the outer display.
        xcrun simctl spawn "$device" "$work/duopose" -position="$variant" -deviceOrientation=portrait -duration=0 -wait
        sleep 2
        [[ "$variant" == closed ]] && display=1 || display=3
        [[ -n "$force_display" ]] && display=$force_display
    elif [[ "$variant" == landscape ]]; then
        orientation=landscape
    fi
    for scheme in "${schemes[@]}"; do
        run="$out/$config-$scheme"
        rm -rf "$run"; mkdir -p "$run"
        xcrun simctl ui "$device" appearance "$scheme"
        # A still clock: a minute turning over would read as motion.
        xcrun simctl status_bar "$device" override --time "9:41" --batteryState charged --batteryLevel 100 --cellularMode active --cellularBars 4 >/dev/null 2>&1 || true
        echo "== $config, $scheme"
        # The recording: its start is the wall-clock time "Recording started" appears.
        record=(xcrun simctl io "$device" recordVideo --codec=h264 --force)
        [[ -n "$display" ]] && record+=(--display="$display")
        "${record[@]}" "$run/recording.mov" >"$run/recorder.log" 2>&1 &
        recorder=$!
        for _ in $(seq 1 100); do grep -q "Recording started" "$run/recorder.log" && break; sleep 0.1; done
        python3 -c "import time; print(time.time())" >"$run/recording-start"
        [[ "$platform" == duo ]] && { pose_watch "$run" "$device" & poser=$!; }
        env TEST_RUNNER_FLOW_OUT="$run" TEST_RUNNER_FLOW_DEVICE="$platform" TEST_RUNNER_FLOW_POSE="${variant:-default}" \
            TEST_RUNNER_FLOW_SCHEME="$scheme" TEST_RUNNER_FLOW_ORIENTATION="$orientation" \
            xcodebuild test-without-building -project Shepherd.xcodeproj -scheme "Shepherd UI Flows" \
            -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$derived" -clonedSourcePackagesDirPath .build -parallel-testing-enabled NO \
            ${only[@]+"${only[@]}"} >"$run/xcodebuild.log" 2>&1 || {
                echo "FAIL: the UI flows did not run cleanly (see $run/xcodebuild.log)"; grep -E "error:|failed|Failing" "$run/xcodebuild.log" | head -10
                status=1
            }
        kill -INT "$recorder" 2>/dev/null || true
        wait "$recorder" 2>/dev/null || true
        recorder=""
        [[ -n "$poser" ]] && { kill "$poser" 2>/dev/null || true; wait "$poser" 2>/dev/null || true; poser=""; }
        grep -E "Test Case .* (passed|failed|skipped)" "$run/xcodebuild.log" | sed -E 's/.*Test Case .-\[ShepherdUIFlows\.([A-Za-z]+) ([A-Za-z]+)\]. (passed|failed|skipped).*/  \2 \3/' || true
        if [[ ! -s "$run/events.json" ]]; then
            echo "FAIL: no flow ran on $config"; status=1; summary+=("$config $scheme: no flow ran"); continue
        fi
        # A step that turns the screen or changes the Duo's pose ends in a window of another shape: each shape is analyzed on its own
        # (events-<n>.json holds its steps), the usual one alone writing report.json and sheets/.
        shapes=$(python3 - "$run/events.json" <<'PY'
import json, sys
path = sys.argv[1]
log = json.load(open(path))
groups = {}
for step in log["steps"]:
    w = step.get("window") or log["window"]
    groups.setdefault((round(w["w"]), round(w["h"])), []).append(step)
for index, (shape, steps) in enumerate(groups.items()):
    name = path if len(groups) == 1 else path.replace("events.json", f"events-{index}.json")
    if len(groups) > 1:
        sub = dict(log); sub["steps"] = steps; sub["window"] = steps[-1].get("window") or log["window"]
        json.dump(sub, open(name, "w"), indent=1)
    print(round(shape[0]), name)
PY
)
        : >"$run/report.txt"
        n=0
        while read -r width events; do # the path last: it may hold spaces ("Application Support")
            suffix=""; [[ "$events" == "$run/events.json" ]] || suffix="-$n"
            # One recording per device at a time: only the steps whose window ends on the recorded display can be analyzed (the Duo's
            # outer display is 466pt wide, the inner one wider); a flow that changes the pose is run once per display (-D).
            if [[ "$platform" == duo ]] && [[ ( "$width" -lt 600 && "$display" != 1 ) || ( "$width" -ge 600 && "$display" == 1 ) ]]; then
                echo "not analyzed: steps ending on the ${width}pt-wide display (recording display $display; run with -D to record the other)"
                n=$((n + 1)); continue
            fi
            # The analyzer always ends with a verdict. Without one it crashed: once more, then it is a failure,
            # never an "ok".
            for _ in 1 2; do
                "$analyzer" "$run/recording.mov" "$events" --start "$(cat "$run/recording-start")" \
                    --sheets "$run/sheets$suffix" --json "$run/report$suffix.json" </dev/null >"$run/analysis.txt" 2>&1 || true
                grep -qE "^(OK|FINDINGS): " "$run/analysis.txt" && break
                echo "NOT ANALYZED: the analyzer gave no verdict" >>"$run/analysis.txt"
            done
            tee -a "$run/report.txt" <"$run/analysis.txt"
            n=$((n + 1))
        done <<<"$shapes"
        if grep -q "^NOT ANALYZED" "$run/report.txt"; then status=1; summary+=("$config $scheme: not analyzed, the analyzer crashed")
        elif grep -q "^FINDINGS" "$run/report.txt"; then status=1; summary+=("$config $scheme: $(grep '^FINDINGS' "$run/report.txt")"); else summary+=("$config $scheme: ok"); fi
    done
done
echo
echo "Results in $out"
printf '%s\n' "${summary[@]}"
[[ "$report" == true ]] && exit 0
exit $status
