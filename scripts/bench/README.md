# Harness benchmark: Kestrel against pi

Measures a thread on each harness inside Shepherd's own host: the real `SessionServer` starts each engine as the app
does, the same prompts go to both in alternating order, and every RPC event is timed where the host reads it
(`SessionServer.rpcProbe`, tests only). The results and the method are in
[docs/benchmarks/kestrel-vs-pi.md](../../docs/benchmarks/kestrel-vs-pi.md).

| File | What it is |
| --- | --- |
| `Tests/ShepherdSessionsIntegrationTests/HarnessBenchmarkTests.swift` | The scenarios, the probe and the measurements. Opt-in (`KP_BENCH`). |
| `fake-openai.mjs` | The offline provider: fixed chat-completions streams, logging when each request arrived and when its answer's first and last bytes went out. |
| `evals/tasks.json` | Ten small coding tasks, each with files and a shell check. |
| `run.sh` | Builds the test target optimized (`-c release -enable-testing`) and runs one mode. |
| `summarize.py` | Medians, p90, spread and Kestrel − pi with a bootstrap interval; writes CSV and Markdown. |

## Running

Nothing here touches the installed Shepherd, its support folder or `~/.pi`: the host runs on scratch paths under the
test isolation (`Tests/ShepherdTestIsolation`).

```bash
python3 scripts/pi_engine.py stage
# Kestrel as the app serves it: Shepherd's own executable, Release. Ad-hoc signed without the hardened runtime, so
# dyld loads its frameworks without a team ID.
xcodebuild -project Shepherd.xcodeproj -scheme 'Shepherd (Prod)' -configuration Release -destination 'platform=macOS' \
  -derivedDataPath /tmp/kpbench/dd -onlyUsePackageVersionsFromResolvedFile CODE_SIGN_IDENTITY=- build
codesign --force --sign - /tmp/kpbench/dd/Build/Products/Release/Shepherd.app/Contents/MacOS/Shepherd
export KP_BENCH_KESTREL=/tmp/kpbench/dd/Build/Products/Release/Shepherd.app/Contents/MacOS/Shepherd

scripts/bench/run.sh offline /tmp/kpbench/results          # no network, no account
scripts/bench/run.sh real /tmp/kpbench/results KP_BENCH_MODEL=openai-codex/gpt-6.3-astra KP_BENCH_THINKING=low
scripts/bench/run.sh evals /tmp/kpbench/results KP_BENCH_MODEL=openai-codex/gpt-6.3-astra KP_BENCH_THINKING=low
scripts/bench/summarize.py /tmp/kpbench/results/*.jsonl --csv-dir docs/benchmarks/kestrel-vs-pi --markdown /tmp/kpbench/summary.md
```

| Variable | Default | Meaning |
| --- | --- | --- |
| `KP_BENCH` | – | `offline`, `real` or `evals` |
| `KP_BENCH_OUT` | – | Where the JSON lines go (`run.sh` sets it) |
| `KP_BENCH_REPS` / `KP_BENCH_CONTEXT_REPS` | 10 / same | Repetitions per scenario, after one warm-up rep |
| `KP_BENCH_SCENARIOS` | `start,trivial,long,tools,context` | Which to run |
| `KP_BENCH_MODEL`, `KP_BENCH_THINKING` | `openai-codex/gpt-6.3-astra`, `low` | Real runs: the catalog id both harnesses are asked for |
| `KP_BENCH_KESTREL` | the test's `shepherd-kestrel-engine` | The Shepherd executable to serve Kestrel (`--kestrel-rpc` is added) |
| `KP_BENCH_PI_HOME` | `/tmp/kpbench/pi-home` | Real runs: the pi home with a ChatGPT sign-in (`auth.json`) |
| `KP_BENCH_MAX_LOAD`, `KP_BENCH_QUIET_WAIT` | unset, 600 | Wait for the one-minute load average to drop under this before each rep |
| `KP_BENCH_EVAL_ROUNDS` | 1 | Times through the task set |

Real runs need sign-ins. Kestrel uses its own ChatGPT account where it keeps it
(`~/Library/Application Support/Kestrel/OpenAI`), so a real run keeps the person's home folder for Kestrel. Pi needs an
`openai-codex` entry in `$KP_BENCH_PI_HOME/auth.json`: sign in there with the staged engine
(`PI_CODING_AGENT_DIR=$KP_BENCH_PI_HOME .build/pi-engine/Helpers/node .build/pi-engine/Resources/pi-engine/dist/bundle/cli.js`, then `/login`),
or copy an access token without its refresh token, so the copy can never rotate the original sign-in.
