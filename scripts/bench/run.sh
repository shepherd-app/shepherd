#!/bin/sh
# Builds the harness benchmark optimized (Release, with testing enabled for @testable) and runs one mode of it.
#
#   scripts/bench/run.sh offline|real|evals <results dir> [env overrides...]
#
# Needs the staged pi engine (python3 scripts/pi_engine.py stage) and, for Kestrel as the app runs it, a Release
# Shepherd executable in KP_BENCH_KESTREL (see scripts/bench/README.md). Results are JSON lines in <results dir>.
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
mode=$1; out=$2; shift 2
cd "$root"
target=ShepherdSessionsIntegrationTests
if [ "${KP_BENCH_SKIP_BUILD:-0}" != 1 ]; then
  nice -n 10 swift build -c release --target "$target" -Xswiftc -enable-testing --disable-index-store
fi
toolchain=$(dirname "$(dirname "$(xcrun --find swift)")")
platform="$(xcrun --show-sdk-platform-path)/Developer"
mkdir -p "$out"
exec env KP_BENCH="$mode" KP_BENCH_OUT="$out" SHEPHERD_ENGINE_SMOKE="${SHEPHERD_ENGINE_SMOKE:-$root/.build/pi-engine}" "$@" \
  DYLD_FRAMEWORK_PATH="$platform/Library/Frameworks" DYLD_LIBRARY_PATH="$platform/usr/lib" \
  "$toolchain/libexec/swift/pm/swiftpm-testing-helper" \
  --test-bundle-path "$root/.build/release/$target.xctest/Contents/MacOS/$target" \
  --testing-library swift-testing --filter HarnessBenchmarkTests
