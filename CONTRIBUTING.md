# Contributing to Shepherd

Shepherd is an opinionated macOS app for supervising coding agents: native agent threads, with
real terminals only as tabs under a thread. Keep changes focused on that. Discuss substantial
unsolicited changes before implementing them. An accepted issue or explicit maintainer request
is enough to start; no separate issue or plan is required.

## Read first

Start with [AGENTS.md](AGENTS.md), the affected code and only the relevant reference sections.
Read [ARCHITECTURE.md](ARCHITECTURE.md) when changing ownership or data flow. For UI, follow
[DESIGN.md](DESIGN.md) and the surface's board in `docs/design/boards/`. No repository-wide
reading pass is needed.

## Branches

Branch from `nightly` and target `nightly` with your pull request. Use `feat/…` for features and
`fix/…` for fixes. Squash-merge PRs into `nightly`.

## Build and run

For package code, `scripts/check.py <TestTarget> '<suite or test>'` builds the selected target and runs the filtered tests. No separate app build is needed for package tests.

Build the app when the change needs app-level validation, such as launcher, resources or Xcode
configuration changes. Use `Shepherd (Dev)` with disposable state, never an installed copy.
[Build instructions](docs/build-and-run.md) cover engine staging and the pinned-package Xcode
command. There is no `swift run` path for the GUI.

## Tests

Use Swift Testing. Run the smallest suite or test selection that protects the affected behavior.
Existing coverage counts; add or extend tests for new behavior or an unprotected regression.
A behavior-preserving refactor does not need new tests just because code moved. Expand validation
for shared changes or a wider regression, not by default.

| Tier | Command | Scope |
| --- | --- | --- |
| Unit | `scripts/check.py <TestTarget> '<affected unit suite>'` | Pure logic: no processes, sockets, windows, git, or sleeps. |
| Integration | `scripts/check.py <TestTarget> '<affected integration suite>'` | A real `SessionServer` (`ScratchServer`), stub pi, scratch git repos and off-screen windows. Wait with `eventually(...)`, never fixed sleeps. |
| Previews | `SHEPHERD_PREVIEW_DIR=/tmp/previews scripts/check.py ShepherdPreviewTests '<affected preview>'` | Render affected surfaces and states in light and dark, then inspect the PNGs. Skipped without the variable. A suite's render-only surfaces are one `everySurfaceRenders` test: set `SHEPHERD_PREVIEW_ONLY=<surface name>` to render just one. |
| Extensions | `PI_PACKAGE_DIR=/path/to/pinned/pi/package node --test 'Tests/Extensions/<affected>.test.mjs'` | Bundled extensions against a local fake provider. |
| Release/docs rules | `python3 -m unittest discover -s Tests/Release -p '<affected test file>'` | Packaging, CI and docs guards; `test_doc_links.py` checks that doc links resolve. |

Replace placeholders with the affected suites or files. Full runs (`swift test`, previews enabled
separately) are for shared changes or broader investigations. See [testing](docs/testing.md#local-validation)
for a focused local recipe; docs-only changes need no Swift build or tests.

An opt-in run against a real model is gated on `SHEPHERD_LIVE_MODEL` (for example
`cpa/~anthropic/claude-haiku-latest`). Shared helpers live in `Tests/ShepherdTestKit` (any tier) and
`Tests/ShepherdTestSupport` (integration and previews).
[docs/testing.md](docs/testing.md) describes the tiers, isolation and CI selection.

**Tests must never take your focus or drive your mouse or keyboard.** Test windows are
off-screen, borderless, and ordered back. Tests never post synthetic input and never touch your pi
configuration, sessions, or a running Shepherd.

## Project rules

- Keep changes small, and put code in the narrowest existing owner.
- Don't add abstractions or validation without a current need.
- Protect changed behavior at the smallest useful test boundary; don't duplicate existing coverage.
- Update only docs the change makes inaccurate. Don't create new feature docs unless requested.
- When you change a protocol message, update every consumer and its round-trip test.
- `Extensions/` is the one copy of each pi extension; the app ships it as a resource bundle.
- Use ShepherdUI (`Color.sh`, `Font.sh`, `SH.Space`/`Radius`/`Height`) and its shared
  components, never hardcoded colors, fonts, or sizes. A screen's own dimensions go in its
  domain's `AppLayout+<Domain>.swift`. A new color role must pass the contrast tests in both
  variants.
- Render and inspect affected UI in light and dark from real data. For changed user-facing behavior, follow
  [feature acceptance](docs/testing.md#feature-acceptance) before landing.
- Don't commit credentials, tokens, sessions, logs, caches, or local runtime state.

## Commits

Use Conventional Commit subjects, one logical change per commit:

```text
feat: add remote host filtering
fix: preserve terminal focus after switching
docs: explain the release channels
refactor: simplify session adoption
test: cover stale-session answers
chore: update a dependency
```

Use `feat!:` for a breaking change. Don't add AI or tool attribution lines.

## Pull requests

Fill in the [pull request template](.github/pull_request_template.md). It asks for:

- what changed and why
- the tests you ran and, for behavior changes, what an independent verifier observed on the candidate
- for UI work, the design you built from, every departure from it, and light and dark previews
- for a feature that acts on its own, its bounds, where its data goes, what a restart and Stop do
  to it, and the decisions you made unasked ([docs/rules.md](docs/rules.md))

[PR CI](docs/testing.md#ci) runs its fast tier for a pull request into `nightly` and everything for `master`. Record local checks for the integration suites before merging to Nightly. Docs alone run no Swift. A push to `nightly` builds and ships without rerunning tests.
Investigate failures, including flaky tests; do not weaken assertions to get a green run.

Don't claim checks passed unless you ran them and saw the result.

## Security

Don't open public issues or pull requests for suspected vulnerabilities. Follow
[SECURITY.md](SECURITY.md).
