# Screen capture: show a thread what you see

P1 and P2 (§5) are implemented: Settings › Experiments › Screen capture records the screen to video with a timeline of what happened, boils it down to key frames, and gives the agent a command that pulls any moment of the recording as images, so it can look at the whole video, not only the key frames. Voice (P3) and the rest are plan. The boards are on the **macOS · Screen capture** page of the Shepherd chat UI design, exported to `docs/design/boards/Capture*.png` and `MobileCapture*.png`.

The idea comes from [Scrawl](https://github.com/kitlangton/scrawl) (MIT): press a key in any app, talk, click and draw, press it again, and the agent gets the frames that matter with your words attached. Shepherd builds its own version so the capture goes straight to a thread, without the clipboard or another app. Where we reuse Scrawl's keyframe or crop rules, we credit it in the code.

## 1. What the user does

```mermaid
flowchart LR
  K["Both ⌘ keys, in any app"] --> P{"Permissions on?"}
  P -- no --> G["Capture 1: what it needs"]
  P -- yes --> R["Capture 2–3: recording<br/>talk · click · ⇧-drag ink · ⇧-click pin"]
  R -->|"shortcut or Finish"| V["Capture 4: review<br/>frames · words · note · thread"]
  R -->|esc / ×| X["Discarded"]
  V -->|"↩ Add to draft"| D["Capture 6: waits in that thread's composer"]
  V -->|"⌘↩ Send now"| S["Capture 7: sent, queued if the agent is busy"]
  D --> S
  S --> O["Capture 8: open it from the thread"]
```

| Board | What it shows |
| --- | --- |
| `CapturePermissions` | The first press of the shortcut before the grants are on. Nothing records. Screen Recording is often already on for Computer use. |
| `CaptureStart` | Recording starts on the screen under the pointer when the key is released. For about 3.5 s the capsule shows Area · Window · Screen, plus a row of hints. |
| `CaptureRecording` | Ink, a numbered pin, and a click ripple over another app. The capsule shows time, mic level, the last words heard, and buttons for undo, cancel and finish. |
| `CaptureReview` | The capsule opens into a panel: contact sheet, one line per frame, an optional note, and the suggested thread. Add to draft is the default button. |
| `CaptureDestination` | The thread menu: suggested, recent, new thread in that space, or in another space. |
| `CaptureDraft` | The capture waits above the composer as an attachment that carries its transcript. |
| `CaptureThread` | Sent. The agent looks at the frames, runs `zoom`, and cites `#3 (0:10)`. |
| `CaptureViewer` | Clicking the capture in the thread opens the full-size frame, a timeline with marks and flags, and the transcript. |
| `CaptureSettings` | Settings › Experiments › Screen capture. |
| `MobileCapture`, `MobileCaptureFrame` | iPhone and iPad show the capture and its frames. They don't record. |
| `CaptureSheet` | The contact sheet: the image the agent receives. |

## 2. Behavior

### Starting and stopping

- **Shortcut.** Default: press both ⌘ keys together. This is a modifier-only gesture that Carbon can't register, so Shepherd reads the device-dependent modifier bits (left ⌘ `0x08`, right ⌘ `0x10`; measured `0x100118` with both held) and fires when the second ⌘ goes down while no other modifier is held. Settings › Keyboard can change it to an ordinary chord, which Carbon `RegisterEventHotKey` registers with no permission, or back to both ⌘. The boards still show ⌥⇧C; the user chose both ⌘ afterwards.
- **Start.** Recording starts on the screen under the pointer in Screen mode as soon as the key is released. A press within 0.4 s of the start is ignored, so a double press doesn't create an empty capture.
- **Mode picker.** The capsule shows the modes for about 3.5 s, or for as long as the pointer hovers it. Choosing Area or Window drops the first seconds and opens a picker: click a window, or drag an area. The keys 1, 2 and 3 pick a mode.
- **Finish.** The shortcut again, or the Finish button. Esc or × cancels.
- **App not running.** Without the app, there's no hotkey. The host keeps agents alive, but capture runs in the app, because that's where macOS's Screen Recording and Microphone grants apply.

### While recording

- **Clicks** go through to the app underneath. A global `NSEvent` mouse monitor logs them (no permission needed) and shows a ripple.
- **⇧ held and dragged** draws ink. **⇧ click** (moving under 12 pt and releasing within 1 s) drops a numbered pin. Shepherd reads ⇧ by polling `NSEvent.modifierFlags`, which needs no permission. The overlay passes events through except while ⇧ is down.
- **⌘Z and esc** need a key event tap, which needs Accessibility. Without Accessibility, the capsule's own undo and × buttons do the same job.
- **The overlay and capsule** are non-activating `NSPanel`s, one per screen, set to join all Spaces and to work over full-screen apps. They never take focus away from the app you're using. The recording excludes them (`SCContentFilter` excluding Shepherd's windows), and Shepherd draws the ink onto frames itself from the stroke data. That keeps strokes sharp and lets each one be undone or listed separately.

### What gets kept

A capture is a folder: `<support>/captures/<id>.capture/`.

| File | Contents |
| --- | --- |
| `recording.mov` | ScreenCaptureKit stream of the display under the pointer at 30 fps, HEVC via `AVAssetWriter`, without Shepherd's capture panels and without the ink. The mic (`captureMicrophone`) joins in P3. |
| `capture.json` | Manifest: target (mode, app, bundle id, window title, display, screen size), duration, the video's offset, events (clicks, coarse scrolls, front window changes, ⌘ and ⌃ shortcuts, each with the window it happened in), strokes and pins with their start and end times, key frames with why each was taken and its crop. Older manifests still read. |
| `frames/frame-NN.png` | Key frames, cropped, with the ink drawn on as it stood at that moment |
| `frames-full/` | The same frames uncropped, kept only when a crop was applied |
| `contact-sheet.png` | Key frames in a grid, each with its number and time chips |
| `summary.md` | The text the agent receives (below) |
| `zoom/` | What the agent's `capture frames` and `capture zoom` commands wrote |

**The timeline.** While recording, a global `NSEvent` monitor logs clicks (point, button, the window under it, and with Accessibility the clicked element's title or description, never a text field's value) and coarse scrolls; a half-second poll logs the front app and window title; with Accessibility, the key tap logs chords that hold ⌘ or ⌃. Plain typing is never logged, so a password can't land in a capture. Times are seconds from the start on the clock ScreenCaptureKit stamps frames with.

**Keyframe rules.** These are pure functions, adapted from Scrawl. A frame is a candidate when an ink stroke ends, at a click, at a pin, when the front window changes, or when the screen changes a lot (the video sampled at 4 fps, downscaled, 3% of the pixels changed). The first and last moments are always frames. Candidates less than 0.7 s apart merge into the group's last moment. A capture has at most 12 frames. When there are more, the ones with marks win, then clicks, then window changes, then visual changes. A flag word ("look", "now", "here") and speech join the ranking in P3.

**Crop.** In Screen mode, each frame is cropped to the windows you clicked or drew in around that moment (their bounds come from `CGWindowListCopyWindowInfo` when the click or mark happened), the ink, and what changed on screen since the frame before, padded. A crop that keeps almost the whole screen is dropped. Window and Area captures are already tight, so they aren't cropped.

**Transcription.** `SpeechAnalyzer` with `SpeechTranscriber`, on the Mac, after recording ends. Each sentence is attached to the frame that was on screen when it started. Speech recognition mishears code terms, so the text tells the agent to trust the screen when the two disagree.

### What the agent receives

Each message carries at most 4 images of up to 2 MB each, 5 MB together (`NativeImage.maxPerSend`, `maxBytes`, `maxBytesPerSend`). A capture uses them for the contact sheet plus up to three key frames that have marks (flags in P3), run through `NativeImagePreparation`. The key frames are only the first look: the text tells the agent the whole recording is on disk and how to pull any part of it, frame by frame. The text:

```text
[capture 0:33 · Browser “Checkout · acme-web” · ~/…/captures/7f3a.capture]
Look at the contact sheet first: the marks and clicks only make sense on the images.
Cropped to: where you clicked and drew in Browser (full frames in frames-full/)
- #1 (0:00)
- #2 (0:07) [clicked “Apply”]
- #3 (0:10) ✎① pin 1
- #4 (0:18)
- #5 (0:33)
Timeline:
0:00 Browser “Checkout · acme-web” in front
0:07 clicked “Apply”
0:09 drew ✎①
0:10 dropped pin 1
0:14 scrolled down
0:16 pressed ⌘R
Key frames are only a first look. The whole recording is on disk; step through any part of it frame by frame, above all where something moves or changes between key frames:
'/Applications/Shepherd.app/Contents/MacOS/Shepherd' capture frames '/Users/…/7f3a.capture' --from 0:08 --to 0:12 --fps 8
'/Applications/Shepherd.app/Contents/MacOS/Shepherd' capture zoom '/Users/…/7f3a.capture' --at 0:10 --span 2 --frames 12
# zoom also takes --at "a phrase from the timeline", or --mark 3 for key frame #3
'/Applications/Shepherd.app/Contents/MacOS/Shepherd' capture timeline '/Users/…/7f3a.capture'
Each prints the images' paths with their times and what happened then; read the images it names.

Only on the narrow window. Wide is fine.
```

The last paragraph is your note. The block has no blank line, so the card finds the note after the first one. The instructions travel inside the message, so threads that never receive a capture pay no tokens for them. There is no new tool and no new prompt line (`docs/context-budget.md`).

**The `capture` command** is the Shepherd executable itself, named by the running app's absolute path (`Bundle.main.executablePath`, shell-quoted), so Dev, Nightly and release builds each name their own binary and the agent needs no `PATH` change. The launcher handles `capture …` before anything of the app starts: no window, no Dock icon, no host. It reads only `<id>.capture` folders directly inside this edition's captures folder (or `latest`) and writes only into the capture's `zoom/`.
- `frames <capture> --from M:SS --to M:SS [--fps N] [--full]`: PNGs of every frame in the span (4 fps by default, at most 120; past that it says to narrow the span), ink drawn on as it stood then, cropped like the nearest key frame unless `--full`. It prints each path with its time and what happened within half a step of it.
- `zoom <capture> (--at M:SS | --at "phrase" | --mark N) [--span S] [--frames N] [--full]`: one grid sheet of N frames (12 by default) over S seconds (2) around a time, the first timeline event a phrase matches, or key frame #N. It prints the sheet's path, each cell's time and what happened near it. Phrases search the timeline now and the transcript in P3.
- `timeline <capture>`: every event and key frame with exact times, points and apps. `inspect <capture> [--json]`: the summary, or `capture.json`.

All of them decode `recording.mov` with AVFoundation, so ffmpeg isn't needed. Once Keep has deleted the video they say so and point at `frames/`. The command only works on the Mac that recorded the capture. For a thread on another Fleet Mac, the command lines are left out and the text says the frames are on another Mac (P4).

### Choosing the thread

The suggestion is ranked, first match wins:

1. The front window is a browser showing `localhost:<port>` (or `127.0.0.1`, `*.localhost`), and a Shepherd App on that port belongs to a thread. Shepherd reads the URL through Accessibility (`AXURL` on the web area) when that's allowed. Otherwise it skips this step and never asks for Automation.
2. The thread you last sent a capture to, if that was within 30 minutes.
3. The thread focused in Shepherd.

The menu lists the suggestion, recent threads, "New thread in <space>" (the capture becomes its first message), and "New thread in another space…". Settings can change the first-ranked rule to "The thread I last used".

### Draft and send

- **Add to draft (↩)** attaches the capture to that thread's composer. It isn't sent. The attachment is a new kind next to images: when sent, it adds the text block above, plus the images, to whatever you typed. Like image attachments today, it is held in memory. If the app quits, the folder is still there, and Open Latest Capture in the menu bar reattaches it.
- **Send now (⌘↩)** sends at once through the normal path. If the agent is busy, the capture waits in Up next like any message. It never starts a turn the user didn't ask for.
- Nothing is sent on its own. Every capture passes through review first; that is the only setting in v1.

### In the thread

On Mac, iPhone and iPad, a user message whose text starts with `[capture …]` is drawn as a capture card: the contact sheet with a "▶ Capture 0:33 · 6 frames" label. The presentation model recognizes it once, never inside `body`. The rest of the text stays visible as your note. Clicking the card on the Mac opens the viewer when the capture's folder is in this Mac's captures folder, else the image viewer. The viewer plays the recording with the ink drawn over it as it was at each moment, a timeline with a tick per key frame (ink-colored where marks first show), and "Said and done": the key frames, the marks and the rest of the timeline, each row seeking there. Show in Finder and Export video… are in its header. Once the video is gone it pages through the key frames. On the phone, it opens the frame pager over the images in the message. Getting every frame onto the phone needs a remote request; that's open question Q2.

### Keeping and cleaning up

- Video and audio are deleted after 7 days by default (1 day, 7 days, 30 days or Never delete), and the rest of the folder after 30 days (or the video's time, if longer). Never delete keeps everything. The images sent to a thread live in its session no matter what.
- Clean-up runs at launch and once a day, at background priority, only while the experiment is on.
- Settings shows how many captures there are and their total size, with Show in Finder.

## 3. Platforms

| | Mac | iPhone and iPad |
| --- | --- | --- |
| Record | Yes | No. iOS can't record other apps without a ReplayKit broadcast extension, which would be a project of its own. |
| See captures in a thread | Card plus viewer | Card plus frame pager (`MobileCapture`, `MobileCaptureFrame`) |
| Send a capture to a thread on another Mac | Yes, as images and text. The zoom line is left out. | n/a |

## 4. Architecture

```mermaid
flowchart TB
  subgraph App["Shepherd.app (holds the TCC grants)"]
    HK["CaptureHotkey (Carbon)"] --> CS["CaptureController (@Observable, main actor)"]
    CS --> OV["CaptureOverlay: NSPanel per screen + capsule"]
    CS --> RC["CaptureRecorder: SCStream → AVAssetWriter"]
    CS --> EV["CaptureEventLog: clicks, scrolls, front window, shortcuts"]
    RC --> BU["CaptureBuilder (off main): keyframes, crop, ink, contact sheet"]
    EV --> BU
    BU --> RV["Review panel"] --> CM["Composer attachment / send"]
  end
  CM --> SS["SessionServer: existing prompt + images path"]
  AG["agent bash: Shepherd capture frames / zoom / timeline"] --> BU2["CaptureCommand + CaptureVideo (AVFoundation)"]
```

- **Logic with no UI** lives beside the UI in `Sources/ShepherdApp/Capture/`, since the command runs from the app's own executable: the manifest and timeline (`CaptureCore`, `CaptureTimeline`), keyframe selection, crop, sheet layout and Keep rules (`CaptureKeyframes`), the recorder (`CaptureRecorder`), frame extraction and the builder (`CaptureVideo`), and the command (`CaptureCommand`). The summary text and the card parser are in `Sources/ShepherdRemote/CaptureText.swift`, shared with iOS. The pure parts are unit-tested; the command and the builder have an integration test on a movie written in the test.
- **UI** goes in `Sources/ShepherdApp/Capture/`: hotkey, session, overlay, capsule, review panel and viewer, all built from ShepherdUI tokens. Ink takes its color from a ShepherdUI token (the boards draw it a deep orange; which token is settled in P1), and new glyphs (pen, pin, stop) become `SHGlyph` cases.
- **No new remote or extension messages in v1.** A capture is a normal prompt with images. If Q2 adds a remote frame fetch, it gets the full contract: enum case, `Kind`, codec arms, round-trip row and `speaksFor`.
- **Persisted settings** (enabled, hotkey, first-ranked rule, Keep, and in P3 mic and language) decode with defaults.
- **The feature ships under Experiments, off by default.** Turning it off unregisters the hotkey and stops the clean-up timer.

## 5. Phases, one PR each into `nightly`

| # | Ships | Usable on its own as |
| --- | --- | --- |
| P1 | Experiment switch, hotkey, permissions sheet, overlay with ink and pins, capsule. Finishing takes **one screenshot** with the ink drawn on, then review and draft or send. iOS gets the capture card. | Annotated screenshots of any app, sent to a thread |
| P2 | ScreenCaptureKit video, the timeline, keyframes, crop, contact sheet, `capture.json`, the `capture` command (`frames`, `zoom`, `timeline`, `inspect`), viewer, Keep | Silent recordings the agent can step through end to end, starting from key frames |
| P3 | Microphone, `SpeechAnalyzer`, words per frame, flag words, phrase search over the transcript, Voice settings | The full Scrawl-style capture |
| P4 | Localhost to thread routing, iOS frame pager, Fleet note | Captures routed to the right thread and readable everywhere |
| Later | An optional "watch" pass that sends the video to a video model (Gemini) for a description. It sends the recording off the Mac, so it waits for the user's OK. | Agents that get a narrated summary as well |

## 6. Validation

- **Unit (Swift Testing):**
  - keyframe selection on recorded event logs (merging, the 12-frame limit, flag words)
  - crop union
  - assigning sentences to frames
  - summary text, byte for byte
  - routing rank
  - manifest decoding with missing fields
  - message image budget (4 images, 2 MB each)
- **Integration:**
  - `capture frames` and `capture zoom` on a `.mov` the test writes produce the right count and times; the builder makes key frames, crops and the summary from it
  - a capture attachment sent through `SessionServer` arrives with its images and text
- **Manual, Dev app**, because tests must never take focus or post input:
  - hotkey over a full-screen app and across two displays
  - ink with ⇧
  - clicks pass through
  - a Screen Recording grant given mid-session
  - light and dark renders of the review panel, viewer and settings
  - the iOS card in both themes

## 7. Risks

- **The Screen Recording grant** often needs a relaunch before a running app can use it. The permissions sheet says so. Agents survive the relaunch because the host owns them. Dev, Nightly and release builds each need their own grant.
- **The overlay over full-screen apps and other Spaces.** It needs `.canJoinAllSpaces` plus `.fullScreenAuxiliary` and a level above the menu bar. We test this on two displays before P1 ships.
- **Frame quality.** Too many frames costs the agent tokens; too few loses the bug. The 12-frame cap and the ranking need tuning on real captures.
- **Hardened runtime.** The microphone needs `com.apple.security.device.audio-input` and `NSMicrophoneUsageDescription`. That is a signing change, so it waits for D1.

## 8. Decisions and open questions

- **D1, permissions.** Add the audio-input entitlement and the microphone usage string, starting in P3 (asked earlier, not yet answered). P1 and P2 need only Screen Recording.
- **D2, routing.** As in §2. Confirm.
- **D3, never auto-send.** Review always comes first, and Add to draft is the default.
- **D4, platforms.** The Mac records; iPhone and iPad view.
- **D5, look.** As the boards are drawn now (revision 4386): a light floating bar with a black Finish button, and deep orange ink.
- **Q1, default shortcut.** Decided: both ⌘ keys, changeable in Settings › Keyboard.
- **Q2, every frame on the phone.** Should the phone fetch frames from the Mac (a new remote request), or only page through the images in the message? The board shows "Frame 3 of 6", which needs the fetch.
- **Q3, a capture without a Shepherd thread.** Should we also offer "Copy to clipboard" for agents outside Shepherd? It's cheap, but it isn't drawn.
