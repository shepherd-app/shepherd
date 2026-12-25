# Screen capture

> Settings ▸ Experiments ▸ Screen capture (off by default). P1–P3 (recording, key frames, voice) shipped; P4 is [open](#open-work).

**User model:** to the person, a capture is a **video** (poster + `▶` in review, draft, thread, and viewer). Key frames, contact sheet, and per-frame images are for the agent only.

Boards: `docs/design/boards/Capture*.png`, `MobileCapture*.png` (note: app uses both `⌘` instead of `⌥⇧C`, and video instead of contact sheet/frames in UI). Keyframe/crop logic adapts [Scrawl](https://github.com/kitlangton/scrawl) (MIT).

## Behavior

- **Trigger & capture:** runs in the Mac app (owns Screen Recording + Microphone grants). Press both `⌘` keys (left/right `⌘` bits `0x08`/`0x10`, or a custom chord in Settings ▸ Keyboard) to record the screen under the pointer; 0.4 s debounce prevents empty captures. Finish with shortcut/Finish; discard with `Esc`/`×`.
- **While recording:** clicks pass through and log; `⇧`-drag draws ink; `⇧`-click drops a pin; overlay panels never take focus and stay out of the recording. `⌘Z`/`Esc` require Accessibility (otherwise use capsule buttons).
- **Storage (`<support>/captures/<id>.capture/`):** `recording.mov`, `capture.json` (new fields must decode with defaults), `poster.jpg`, `frames/`, `frames-full/`, `contact-sheet.png`, `summary.md`, `zoom/`. All I/O goes through `CapturePaths` (refuses symlinks).
- **Privacy:** plain typing and text-field values are never logged; only `⌘`/`⌃` chords and (with Accessibility) clicked element titles/descriptions log.
- **Key frames & speech:** max 12 frames (always first/last + marks, flag words, clicks, window/screen changes). Transcribed via `SpeechAnalyzer` or Parakeet; standalone "look"/"now"/"here" flags a moment (`⚑`).
- **What the agent receives:** ordinary prompt + images (contact sheet + ≤ 3 marked frames within `NativeImage` limits; zero token overhead when unused, [context-budget.md](../context-budget.md)). Prompt starts with `[capture ` (triggers video card rendering; format pinned in [`CaptureTextTests`](../../Tests/ShepherdRemoteUnitTests/CaptureTextTests.swift)), includes key frames, timeline, and CLI commands (absolute Shepherd binary path, writes only to `zoom/`, recording Mac only):

```
capture frames <capture> --from M:SS --to M:SS [--fps N] [--full]
capture zoom <capture> (--at M:SS | --at "phrase" | --mark N) [--span S] [--frames N] [--full]
capture timeline <capture>
capture inspect <capture> [--json]
```

- **Routing & sending:** review suggests focused or most recent thread (or last captured thread within 30 min via setting). `↩` adds to draft (default); `⌘↩` sends/queues normally. Never sends without review.
- **Playback & retention:** recording Mac plays video; other clients (including iOS, which cannot record) show the poster. Video/audio keep 7 days by default (1/7/30/forever); rest of folder 30 days (runs while experiment is on).

## Release requirements

- Entitlements: `com.apple.security.device.audio-input` in `App/Shepherd.entitlements` and `App/Shepherd.icloud.entitlements`, plus `NSMicrophoneUsageDescription`.
- Manual Dev check required for hotkey, ink, click-through, and multi-display (automated tests cannot take focus or post input).

## Open work

P4 (not yet built):
- Suggest the thread owning the `localhost` port in the front browser (read URL via Accessibility only, never Automation).
- Play video from iOS or another Mac (needs new remote request per [rules.md](../rules.md)).
- For threads on another Fleet Mac, omit local `capture` commands and note the recording is elsewhere.
- Undecided: Copy to clipboard for external agents.
