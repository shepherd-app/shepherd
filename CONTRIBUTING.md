# Contributing to Shepherd

Shepherd is an opinionated app for supervising coding agents: native agent threads, with real
terminals only as tabs under a thread. Keep changes focused on that. Discuss substantial
unsolicited changes before implementing them; an accepted issue or a maintainer's request is
enough to start.

## Read first

[AGENTS.md](AGENTS.md) holds the working rules, for people and agents. Read it, then the affected
code and only the references you need: [ARCHITECTURE.md](ARCHITECTURE.md) for ownership and data
flow, [DESIGN.md](DESIGN.md) and the surface's board in `docs/design/boards/` for UI, and
[docs/rules.md](docs/rules.md) for contracts and other rules that are easy to break.

## Branches

Branch from `nightly` (`feat/…` or `fix/…`) and open your pull request against `nightly`. New pull
requests default to `master`, so change the base. PRs into `nightly` are squash-merged.

## Build and test

Package changes need no app build: `scripts/check.py <TestTarget> '<suite or test>'` builds that
one target and runs the filtered tests. Build the app to validate the launcher, resources, Xcode
configuration or app-only behavior, using `Shepherd (Dev)` with disposable state, never an
installed copy. See [docs/build-and-run.md](docs/build-and-run.md).

Tests use Swift Testing. Default to [fast local checks](AGENTS.md#test-fast-by-default) —
compile what you touched and run its targeted unit/logic tests (`scripts/verify.py` or `scripts/check.py`).
[docs/testing.md](docs/testing.md) has the commands.

**Tests must never take your focus or drive your mouse or keyboard**, and never touch your pi
configuration, sessions or a running Shepherd.

## Commits and pull requests

Use Conventional Commit subjects (`feat:`, `fix:`, `docs:`, `refactor:`, `test:`, `chore:`;
`feat!:` for a breaking change), one logical change per commit, with no AI or tool attribution.

Fill in the [pull request template](.github/pull_request_template.md). A feature that acts on its
own also states its bounds, where its data goes, what a restart and Stop do to it, and the
decisions you made unasked ([docs/rules.md](docs/rules.md)).

[CI](docs/testing.md#ci) does not run on pull requests into `nightly`, and a push to `nightly`
builds and ships without running tests, so run your fast checks before merging. Investigate failures,
including flaky ones; don't weaken assertions, or claim a check passed unless you saw the result.

Don't commit credentials, tokens, sessions, logs, caches or local runtime state.

## Security

Don't open public issues or pull requests for suspected vulnerabilities. Follow
[SECURITY.md](SECURITY.md).
