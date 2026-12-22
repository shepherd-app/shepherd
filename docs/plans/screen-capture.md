# Screen capture: show a thread what you see

Settings › Experiments › Screen capture, off by default. A press of both ⌘ keys records the screen and your voice. You review the capture, then send it to a thread. P1 to P3 (recording, key frames, voice) have shipped; P4 is [open](#open-work).

**To the person a capture is a video**: review, draft, thread and viewer show the recording with a poster and ▶. Key frames, the contact sheet and per-frame images are for the agent; the person's views never show them as frames.

Boards are in `docs/design/boards/Capture*.png` and `MobileCapture*.png`. They differ from the app in three places: they show ⌥⇧C (the user later chose both ⌘), a contact sheet in review and frames on the phone (both became video). The drawn look is a light floating bar, a black Finish button and deep orange ink. Keyframe and crop rules are adapted from [Scrawl](https://github.com/kitlangton/scrawl) (MIT), credited in the code.

## Behavior

### Starting and stopping

- Both ⌘ is a modifier-only gesture that Carbon can't register, so Shepherd reads the left and right ⌘ bits (`0x08`, `0x10`). Settings › Keyboard can set an ordinary chord instead.
- Recording starts on the screen under the pointer. A second press within 0.4 s is ignored, so a double press can't make an empty capture.
- Finish with the shortcut or the Finish button. Esc or × discards.
- Capture runs in the app, not the host, because the Screen Recording and Microphone grants belong to the app.

### While recording

- Clicks pass through and are logged. ⇧-drag draws ink and ⇧-click drops a pin.
- ⌘Z and Esc need Accessibility. Without it, use the capsule's buttons.
- The overlay panels never take focus and are left out of the recording. Ink is drawn onto frames from stroke data.

### What gets kept

A capture is a folder, `<support>/captures/<id>.capture/`: `recording.mov`, `capture.json` (manifest, timeline and transcript; new fields must decode with defaults), `poster.jpg`, `frames/`, `frames-full/` (when cropped), `contact-sheet.png`, `summary.md` and `zoom/`. All file access goes through `CapturePaths`, which refuses symlinks; keep it that way.

**Privacy.** Plain typing is never logged, so a password can't land in a capture. A clicked element's title or description is logged only with Accessibility, never a text field's value. Only chords holding ⌘ or ⌃ are logged.

**Key frames.** At most 12. The first and last moments are always kept; marks, flag words, clicks, window changes and large screen changes add candidates.

### Transcription

On the Mac, by Apple's `SpeechAnalyzer`, or by Parakeet when Dictation is on with Parakeet installed and it knows the language. Saying "look", "now" or "here" as a sentence of its own flags the moment (⚑). Without the microphone grant or the speech model the capture is silent.

### What the agent receives

The capture is an ordinary prompt with images: no new message, tool or prompt line, so threads that never get one pay no tokens ([context budget](../context-budget.md)). Images are the contact sheet plus up to three marked frames, within the send limits in `NativeImage`.

The text starts with `[capture `, which is how every client draws the message as a video card. It lists the key frames with their marks and words, a short timeline, and commands that pull any moment of the recording. The block has no blank line: the first one separates it from the user's note. The exact text is pinned in [`CaptureTextTests`](../../Tests/ShepherdRemoteUnitTests/CaptureTextTests.swift).

**The `capture` command** is the Shepherd executable, named by absolute path so each edition names its own. It starts no UI or host.

```
capture frames <capture> --from M:SS --to M:SS [--fps N] [--full]
capture zoom <capture> (--at M:SS | --at "phrase" | --mark N) [--span S] [--frames N] [--full]
capture timeline <capture>
capture inspect <capture> [--json]
```

`<capture>` is `latest` or a `.capture` folder directly inside a folder named `captures` (an agent's shell may lack `SHEPHERD_SUPPORT_DIR`). It writes only into the capture's `zoom/`. It works only on the Mac that recorded.

### Choosing the thread

The review suggests the focused thread, else the most recent one. A setting instead suggests the last thread you captured to, if that was within 30 minutes. You can also pick another thread or start a new one.

### Draft and send

- Add to draft (↩) is the default. It puts the capture in that thread's composer, held in memory like an image attachment.
- Send now (⌘↩) uses the normal send path, so it queues if the agent is busy.
- Nothing is ever sent without review.

### In the thread

On the recording Mac the card plays the video in the viewer. Elsewhere, including iPhone and iPad, the poster is cut from the message's images and a tap shows it large. iOS can't record: recording other apps would need a ReplayKit broadcast extension.

### Keeping and cleaning up

Video and audio are kept 7 days by default (1, 7, 30 or forever), and the rest of the folder 30 days or the video's time, if longer. Clean-up runs only while the experiment is on. Images already sent stay in the thread's session.

## Release requirements

- The microphone needs `com.apple.security.device.audio-input` in both `App/Shepherd.entitlements` and `App/Shepherd.icloud.entitlements`, plus `NSMicrophoneUsageDescription`.
- A new Screen Recording grant often needs a relaunch. Dev, Nightly and release builds each need their own.
- Tests must not take focus or post input, so the hotkey, ink, click-through and multi-display behavior need a manual check in the Dev app.

## Open work

P4, none of it built:

- Suggest first the thread that owns the app on the `localhost` port shown in the front browser. Read the URL through Accessibility only; never ask for Automation.
- Play the video from a phone or another Mac. This needs a new remote request with the full [contract](../rules.md).
- For a thread on another Fleet Mac, drop the command lines and say the recording is elsewhere. Today they are always included.

Also undecided: whether to offer Copy to clipboard for agents outside Shepherd.
