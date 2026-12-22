# Instruments audit: open leads and method

A partial profile of the app and host from late 2026, on Debug and DEBUG-probe builds with stub agents. It proves no shipping-build speedup, leak-free result or full coverage. Profile an isolated, optimized build before changing product code on the strength of it.

## Open leads

- **SwiftUI layout.** Scroll-content measurement, resize and worst-step costs in rich threads. No single cause was isolated; don't rewrite the list or remove `AnyView` on aggregate counts.
- **Memory.** A pressured fixture plateaued after its first cycle, but the owners of some extra objects were never identified, and an earlier 316 MB footprint jump is unexplained. Measure long-history switches with a return to baseline, live allocations and physical footprint.
- **Not measured.** Frame pacing, search latency at scale, terminal output floods, the browser and design canvas, large diffs, cold launch, energy, Fleet, remote clients and iOS.

Already settled: first ⌘K and ⌘F costs are inherent focus and layout work (moving the palette into its own view changed nothing downstream, so it was reverted).

## Method

- Use separate scratch support, home, pi, hooks, MCP and repository directories, and stub agents (`STUB_PI_STRESS`), never the installed app.
- Before recording, check the agent count and the selected thread, and that its transcript is advancing. Keep one log per condition.
- Profile app and host one after the other. Start them with `env -i` so a trace doesn't capture your environment.
- A scroll benchmark must send reader-scroll intent before each step, or tail-follow cancels the scroll. `RenderCostReport.scrollingAndResizingRichThreads` does; check the others before trusting their numbers.
- The app's signposts (`OSSignposter`) mark when code ran, not when it reached the screen. Instruments' HTTP Traffic does not see `host.sock` traffic. Check whether an existing signpost answers the question before adding one.
- Sampled stacks overlap and are not elapsed time. SwiftUI update counts are not frames.
- Don't run `scripts/perf/stress.sh` unchanged: it kills by pattern, deletes a directory, uses a fixed port and scripts a window. Stop only processes you own.

Existing reports, run with `SHEPHERD_PERF_REPORT=1`: `RenderCostReport`, `InteractionCostReport` and `IdleCostReport`. Off-screen results are not Instruments results.
