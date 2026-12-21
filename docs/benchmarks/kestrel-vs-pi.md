# Kestrel against pi, with a real model

Measured 2026-12-20 on `chore/kestrel-pi-benchmark` (from `feat/kestrel-engine` at e8ceac648). Raw rows, CSVs and the
full metric table are in [kestrel-vs-pi/](kestrel-vs-pi/); the harness is in [scripts/bench](../../scripts/bench/README.md).

## Verdict

With a real model, per-turn latency on the two harnesses is within noise for typical turns. Kestrel is faster to start
and to reopen a thread, and it uses far less memory and CPU. It also never gets prompt-cache hits, which pi does.

| What | pi | Kestrel | Kestrel − pi |
| --- | --: | --: | --- |
| Reopen a thread with an 82k-token history, until it takes a message | 801 ms | 85 ms | **−717 ms (−89%)**, CI [−986, −258] |
| Engine start to `get_state` answered (engine alone) | 271 ms | 47 ms | **−224 ms (−83%)**, CI [−802, −197] |
| New thread start to usable in the host (first start in each pair) | 940 ms | 98 ms | −842 ms (−90%), n=5 each |
| Trivial reply, send to first text | 2,522 ms | 2,338 ms | −183 ms (−7%), CI [−632, +294]: no clear difference |
| ~1.5k-token answer, send to end | 54.5 s | 56.1 s | +1.6 s (+3%), CI [−5.3, +6.7] s: no clear difference |
| Multi-tool turn (3 reads, shell, edit), send to end | 12.1 s | 11.1 s | −1.1 s (−9%), CI [−2.1, +0.2] s: Kestrel probably faster |
| Question over 82k-token history, send to end | 3.57 s | 2.87 s | −0.71 s (−20%), CI [−1.77, +0.27] s: Kestrel probably faster |
| Engine memory (RSS) idle / after the long-context turn | 133 / 168 MB | 27 / 36 MB | −80% / −79% |
| Engine CPU per turn (trivial / long / tools / long-context) | 127 / 416 / 237 / 132 ms | 52 / 125 / 134 / 64 ms | −40% to −70% |
| Evals: 10 tasks × 2 rounds | 20/20 pass, median 9.0 s | 20/20 pass, median 8.9 s | −0.1 s, CI [−1.9, +1.2] s |
| Evals: input tokens (uncached + cached) | 287k + 702k cached | 1,009k, none cached | Kestrel pays for all of it uncached |

"CI" is the 95% bootstrap interval of the difference of medians. Medians are of 10 repetitions per harness, after one
warm-up rep that is left out. p90 for every metric is in [kestrel-vs-pi/summary.md](kestrel-vs-pi/summary.md).

### Findings

- **The model is the wait.** A trivial turn takes about 2.4 s, and nearly all of it is time until the first token. The
  harness's own share of a turn, measured offline (below), is tens of milliseconds. That is under 2% of any real turn.
- **Kestrel gets no prompt caching.** Every Kestrel request reported `cached_tokens: 0`. Pi's same requests read 82k
  of an 82k-token context from cache. Kestrel parses the field (`OpenAIResponsesProvider.swift:259`), so the zero is real:
  pi sends a `prompt_cache_key` and Kestrel sends none. Here this cost no visible latency, since Kestrel was not slower on the
  long-context turn. It does cost ChatGPT plan usage. Uncached input per turn was 75k vs pi's 4.2k on the
  multi-tool turn, 82k vs 57 on the long-context turn, and 3.5× pi's across the evals.
- **The two use different routes for the same sign-in.** Pi's `openai-codex` goes to `chatgpt.com/backend-api`
  (the Codex route). Kestrel's `openai` goes to `api.openai.com/v1/responses` with its plan-scoped ChatGPT token. So part
  of any latency difference is the endpoint, not the harness.
- **No visible streaming on long answers, on either harness.** On the ~1.5k-token answer, first text arrived 49 to
  62 s after sending, and the rest followed within 0.1 to 0.8 s. The model reasons first, then the text comes almost
  at once. "Time to first token" and "total" are therefore nearly equal here.
- **Kestrel's tool turn uses fewer calls.** It makes 3 tool calls to pi's 5, because Kestrel batches its file reads in
  one `codemode` call. Each harness made 4 model requests.
- **Same correctness.** Both passed 20/20 evals, and 10/10 on every checked scenario: the trivial reply, the long answer
  of over 2,000 characters, the edit landing in the tool turn, and the right number recalled from the 82k-token history.

## Setup

| | |
| --- | --- |
| Model | `gpt-6.3-astra` (the newest GPT both list). Shepherd catalog id `openai-codex/gpt-6.3-astra` on both |
| Thinking, speed | `low` on both (gpt-6.3-astra has no `off`), Standard (no `--speed`, no service tier) |
| Pi | pi 1.10.0 (`@earendil-works/pi-coding-agent`), Node 24.21.0, staged engine `.build/pi-engine`, with the extensions an ordinary Shepherd thread loads. Route `openai-codex-responses` → `chatgpt.com/backend-api`. Sign-in: a scratch pi home holding a copy of the Nightly install's `openai-codex` access token, without its refresh token |
| Kestrel | 0.1.12, served by a **Release** `Shepherd.app` (`Shepherd --kestrel-rpc`, `Shepherd (Prod)` scheme, ad-hoc signed). Route `openai` → `api.openai.com/v1/responses`, using Kestrel's own ChatGPT account in `~/Library/Application Support/Kestrel/OpenAI` |
| Host | Shepherd's real `SessionServer` in-process (scratch support folder, `ScratchServer`). Threads started with `startNewAgent`, as the app starts them. The test target was a Debug build; it drives both harnesses the same way |
| Machine | Apple M4 Max, 16 cores, 48 GB, macOS 27.2.1, Xcode 27.2 |
| Load | **Heavy and uncontrolled**: one-minute load average 237 to 745 (median 413) throughout, from other builds and agents. It affects both harnesses. CPU-bound startup is inflated most |
| Usage | 286 model requests across both harnesses (latency runs, warm-ups and evals): about 3.67M uncached + 2.45M cached input tokens, and 50k output tokens |

## Method

`HarnessBenchmarkTests` hooks the host's RPC event path (`SessionServer.rpcProbe`, tests only). It records when each
event from the engine reached the host and when `RPCThreadState` had applied it. From those records:

- **Start:** `startNewAgent` until the thread can take a message (its state, history, stats and commands have landed).
  Separately, the same command and environment are run alone and timed until it answers `get_state` (`raw_get_state_ms`).
- **Turn:** a `send` through `nativeThread`, as a client sends it. TTFT is the time to the first `text_delta` the host
  read. Total runs to `agent_end`. `wait_ms` is the time from each model request's start (the send, or the last tool's
  end) to its first delta, summed. `host_ms` is the time the host spent applying the turn's events.
- **Resume:** the engine is stopped (Shepherd's Stop) and respawned on the same session, the way reopening a thread after
  a relaunch does. The time runs until the history is back and the thread can take a message.
- **CPU and memory:** `proc_pid_rusage` of the engine process and its children, before and after each turn.
- **Order:** each rep runs both harnesses, and which goes first alternates every rep. Each thread runs in a fresh
  fixture folder. Long context: one 82k-token message builds each harness's thread once, then each rep resumes it and
  asks for one function's value.
- **Evals:** 10 small tasks ([scripts/bench/evals/tasks.json](../../scripts/bench/evals/tasks.json)), each in a fresh
  folder and thread and checked by a shell command afterwards. Two rounds, with the order alternating per task.

### Harness overhead without a model

An offline control ran the same scenarios against `scripts/bench/fake-openai.mjs`, a local endpoint that answers with
fixed streams (12 reps, Release test build, before the start-order fix below). Kestrel's overhead was lower in every
scenario: trivial turn 42 vs 87 ms, multi-tool turn 104 vs 164 ms, resume 44 vs 252 ms, long streamed answer 68 vs 75 ms.
Shepherd's own side was well under 10 ms per turn on both: under 2 ms of event handling for a short turn, and 7 ms for
1,500 streamed deltas. Those raw rows were deleted when the run was restarted and are not in this folder. The real-model
run was then asked for instead, so the offline numbers are indicative only.

## Caveats

- **The second start in each pair is slow on both harnesses.** In the host, whichever thread starts second in a rep
  takes about 1.2 to 2.3 s to become usable, even though its engine answers `get_state` in its usual time. Kestrel's
  medians are 98 ms first vs 1,358 ms second, pi's 940 ms vs 1,257 ms. The bench waits for the previous engine to exit
  first, so the delay is in the host after a thread is deleted. It is unexplained. That's why the start row above uses
  only first-in-pair starts (n=5) and the engine-alone time. Resume involves no deletion and doesn't show it.
- **Network and model variance dominate turn times.** With n=10, a difference under about 10% of a turn is not
  distinguishable.
- The two harnesses reach OpenAI by different endpoints, as noted above. This is how each runs in Shepherd, not a
  like-for-like transport.
- Pi's Shepherd extensions add their own requests, such as thread naming, which are not counted in the turn times.
- The machine was heavily loaded, so absolute start times are higher than on an idle Mac. Kestrel's 47 ms engine
  start is close to the offline 33 ms; pi's 271 ms compares with 246 ms offline.
