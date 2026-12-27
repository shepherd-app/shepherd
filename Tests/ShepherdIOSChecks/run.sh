#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mode=${1:-all}
case "$mode" in all|--fast|--sidebar-only) ;; *) echo "Unknown check selection: $mode" >&2; exit 2 ;; esac
# It compiles for a minute or more, so on a Mac that people share it takes its turn with the other builds. CI runs one job at a time.
if [ -z "${GITHUB_ENV:-}" ] && [ -z "${SHEPHERD_IOS_CHECKS_QUEUED:-}" ]; then
    SHEPHERD_IOS_CHECKS_QUEUED=1 exec python3 scripts/machine_queue.py run build -- bash Tests/ShepherdIOSChecks/run.sh "$@"
fi
build=$(mktemp -d /tmp/shepherd-ios-check.XXXXXX)
if [ -n "${GITHUB_ENV:-}" ]; then printf 'MOBILE_CLIENT_CHECK_BUILD=%s\n' "$build" >> "$GITHUB_ENV"; fi
# Retain compiler outputs on failure; CI collects this owned root with the failing log, and removes it itself.
trap 'result=$?; if [ "$result" -ne 0 ]; then echo "Retained failed client check: $build"; elif [ -z "${GITHUB_ENV:-}" ]; then rm -rf "$build"; fi' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
flags=(-j 4 -sdk "$sdk" -target "$(uname -m)-apple-macos26.0" -swift-version 5 -package-name Shepherd -I "$build" -L "$build")
xcrun swiftc "${flags[@]}" -parse-as-library Tests/ShepherdIOSChecks/Fixtures/FixtureCheck.swift \
    Tests/ShepherdIOSChecks/FixtureReadinessCheck.swift -o "$build/readiness-check"
"$build/readiness-check" success | grep -q '^FIXTURE READY readiness-check$'
for failure in timeout failed-check cancelled; do
    if "$build/readiness-check" "$failure" > "$build/readiness.log" 2>&1; then
        echo "FAIL: readiness $failure succeeded"; exit 1
    fi
    grep -q '^FIXTURE FAILED .*snapshot\|^FIXTURE FAILED .*proposal pins' "$build/readiness.log"
    if grep -q '^FIXTURE READY' "$build/readiness.log"; then
        echo "FAIL: readiness $failure emitted READY"; exit 1
    fi
done
echo 'PASS: fixture readiness failures exit without READY'

# The three modules are kept in .build under a digest of all they are made from, so a run that changed none of it only compiles
# the checks. CI always compiles them.
modules_digest() {
    { xcrun swiftc --version 2>&1; echo "$sdk $(uname -m)"
      shasum -a 256 Tests/ShepherdIOSChecks/run.sh Sources/ShepherdCore/*.swift Sources/ShepherdProtocol/*.swift Sources/ShepherdRemote/*.swift
    } | shasum -a 256 | cut -c1-32
}
digest=$(modules_digest)
kept=.build/ios-checks/$digest
if [ -z "${GITHUB_ENV:-}" ] && [ -d "$kept" ] && /bin/cp -c "$kept"/* "$build/"; then
echo "Core, Protocol and Remote are unchanged since they were last compiled"
else
for module in ShepherdCore ShepherdProtocol ShepherdRemote; do
    links=(-L "$build")
    if [[ "$module" != ShepherdCore ]]; then links+=(-lShepherdCore); fi
    if [[ "$module" == ShepherdRemote ]]; then links+=(-lShepherdProtocol); fi
    xcrun swiftc "${flags[@]}" "${links[@]}" -enable-testing -emit-library -emit-module \
        -module-name "$module" -emit-module-path "$build/$module.swiftmodule" \
        Sources/"$module"/*.swift -o "$build/lib$module.dylib"
done
# Renamed into place whole, and not kept when an edit during the compile may have missed the compiler. Another run from this
# checkout can clear the folder meanwhile: then nothing is kept, which is no failure.
if [ -z "${GITHUB_ENV:-}" ] && [ "$(modules_digest)" = "$digest" ]; then
    partial=.build/ios-checks/partial-$$
    { rm -rf .build/ios-checks && mkdir -p "$partial" && /bin/cp -c "$build"/Shepherd*.swift* "$build"/libShepherd*.dylib "$partial/" &&
        mv "$partial" "$kept"; } || echo "the compiled modules were not kept for the next run"
fi
fi

# A check compiled from its own sources against the three modules, then run.
check() {
    local name=$1; shift
    xcrun swiftc "${flags[@]}" -lShepherdCore -lShepherdProtocol -lShepherdRemote -parse-as-library "$@" -o "$build/$name"
    DYLD_LIBRARY_PATH="$build" "$build/$name"
}
check hosts-check \
    App/iOS/Hosts/MobileHosts.swift App/FilesShared/HostTokens.swift \
    Tests/ShepherdIOSChecks/LoopbackSocket.swift Tests/ShepherdIOSChecks/MobileHostsCheck.swift

check sidebar-check \
    App/iOS/Hosts/MobileHosts.swift App/FilesShared/HostTokens.swift \
    App/iOS/Home/SidebarThreads.swift App/iOS/Search/AgentActions.swift \
    App/iOS/Review/ReviewErrors.swift App/iOS/Terminal/MobileTerminals.swift \
    Tests/ShepherdIOSChecks/TerminalActivityCheck.swift Tests/ShepherdIOSChecks/LoopbackSocket.swift Tests/ShepherdIOSChecks/SidebarThreadsCheck.swift
echo 'SIDEBAR CHECK COMPLETE'
if [ "$mode" = --sidebar-only ]; then exit 0; fi

# --fast is every deterministic check CI runs on each pull request. The pairing handshake stays out of it.
if [ "$mode" = all ]; then
check fleet-device-check \
    App/iOS/Hosts/MobileHosts.swift App/FilesShared/HostTokens.swift App/iOS/Hosts/MobilePairing.swift \
    Tests/ShepherdIOSChecks/FakeFleetMacs.swift Tests/ShepherdIOSChecks/FleetDevicePairingCheck.swift
fi

check fleet-view-check \
    App/iOS/Hosts/MobileHosts.swift App/FilesShared/HostTokens.swift App/iOS/Hosts/MobilePairing.swift \
    Tests/ShepherdIOSChecks/FakeFleetMacs.swift Tests/ShepherdIOSChecks/FleetViewCheck.swift

check fleet-follow-check \
    App/iOS/Hosts/MobileHosts.swift App/FilesShared/HostTokens.swift \
    Tests/ShepherdIOSChecks/FakeFleetMacs.swift Tests/ShepherdIOSChecks/FleetFollowCheck.swift

check files-retention-check \
    App/iOS/Hosts/MobileHosts.swift App/FilesShared/HostTokens.swift \
    App/iOS/Files/ThreadFilesStores.swift App/iOS/Review/ReviewRetention.swift \
    Tests/ShepherdIOSChecks/FilesRetentionCheck.swift | tee "$build/files-retention.log"
grep -q '^FILES RETENTION CHECK COMPLETE$' "$build/files-retention.log"

xcrun swiftc "${flags[@]}" -D DEBUG -lShepherdCore -lShepherdProtocol -lShepherdRemote -parse-as-library \
    App/iOS/Automations/AutomationsStore.swift Tests/ShepherdIOSChecks/AutomationsStoreCheck.swift -o "$build/automations-check"
DYLD_LIBRARY_PATH="$build" "$build/automations-check"
echo 'AUTOMATIONS CHECK COMPLETE'

check project-history-check \
    App/iOS/Projects/ProjectHistoryInput.swift Tests/ShepherdIOSChecks/ProjectHistoryInputCheck.swift

check project-model-check \
    App/iOS/Projects/ProjectConversationModel.swift Tests/ShepherdIOSChecks/ProjectConversationModelCheck.swift

check forge-rows-check \
    App/iOS/Forge/ForgeRows.swift Tests/ShepherdIOSChecks/ForgeRowsCheck.swift

check needs-you-selection-check \
    App/iOS/Home/NeedsYouSelection.swift Tests/ShepherdIOSChecks/NeedsYouSelectionCheck.swift

check recovery-check \
    App/iOS/Hosts/MobileHosts.swift App/FilesShared/HostTokens.swift \
    App/iOS/Thread/ThreadStores.swift App/iOS/Thread/ThreadRecovery.swift \
    Tests/ShepherdIOSChecks/LoopbackSocket.swift Tests/ShepherdIOSChecks/MobileRecoveryCheck.swift
check thread-check \
    Tests/ShepherdIOSChecks/ThreadStoreCheck.swift
check connect-check \
    Tests/ShepherdIOSChecks/RemoteConnectCheck.swift
check backpressure-check \
    Tests/ShepherdIOSChecks/RemoteClientBackpressureCheck.swift
check freshness-check \
    App/iOS/Hosts/MobileHosts.swift App/FilesShared/HostTokens.swift \
    App/iOS/Home/HomeFeed.swift App/iOS/Home/SidebarThreads.swift \
    App/iOS/App/MobileReadiness.swift App/iOS/Review/ReviewRetention.swift \
    App/iOS/Thread/ThreadStores.swift App/iOS/Thread/ThreadRecovery.swift App/iOS/Hosts/ThreadRevisionHints.swift \
    Tests/ShepherdIOSChecks/LoopbackSocket.swift Tests/ShepherdIOSChecks/MobileFreshnessCheck.swift
