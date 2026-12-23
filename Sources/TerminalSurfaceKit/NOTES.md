# TerminalSurfaceKit: GhosttyTerminal integration notes

TerminalSurfaceKit adapts `GhosttyTerminal` (vendored in `Vendor/libghostty-spm`) behind
`TerminalSurfaceModel` and `TerminalSurfaceView`. It serves only the terminal tabs under a thread
(⌘D, ⌘J or an agent's `terminal_*` tools). Agents render natively and never get a surface.

The kit spawns no process: `ShepherdSessions` owns every PTY, and Ghostty's host-managed I/O
(`InMemoryTerminalSession`, chosen as the surface's `.inMemory` backend) carries the bytes. The app
wraps the module in `Sources/ShepherdApp/TerminalHost.swift`; keep engine-facing calls there.

Ghostty also exports `TerminalSurfaceView` and `TerminalSurface`. Inside this module the unqualified
names are ours, and Ghostty's view is `GhosttyTerminal.TerminalSurfaceView`.

## Appearance and configuration

- `TerminalConfiguration.shepherdSurface` sets font (Settings ▸ Appearance, default SF Mono 12.5),
  `font-thicken`, padding and keybind unbinds. The theme, applied last, sets colors and the ANSI
  palette from the ShepherdUI variant. Light or dark is already resolved, so both of Ghostty's
  schemes get the same values.
- `updateAppearance` and `updateConfiguration` mutate the live surface. Never rebuild or replay a
  surface to recolor it, change its font or rebind a key: a TUI repaints at the same moment, and the
  replay can leave stale cell colors or a duplicated prompt.
- A focused surface consumes any key equivalent it has a binding for. So every app chord is unbound
  in `appOwnedChords`, and the user's rebound chords arrive as `extraUnbinds`. Leave Ghostty's copy
  and paste bindings, and ⌘F (it searches scrollback), alone.

## Local patches to keep when refreshing the vendored copy

`git diff 5bf478f5b HEAD -- Vendor/libghostty-spm` shows every change since the import.

- `AppTerminalView.onSelectionChange` and `selectionSnapshot()` (text, origin and line height), for
  the Add to message bar.
- `AppTerminalView`'s host-drop callbacks `acceptsHostDrop` and `onHostDrop`.
- `AppTerminalView+Accessibility.swift` (role, name, visible rows and selection for VoiceOver), its
  `accessibilityText` storage, and `TerminalSurfaceCoordinator.isDisplayVisible` readable.
- Plain Space stays with the focused terminal, so it can't activate a control elsewhere in the
  window.
- A publicly readable `TerminalViewState.attachedView`. Focus and rendering use it instead of
  searching every mounted layout; the model still checks window attachment and delegate ownership.
- A surface is freed through `InMemoryTerminalSession.retireSurface` once no output call uses it.
  The main thread never waits for that, because the output call can be waiting for the main thread.
- `InMemoryTerminalSession.receive(_:completion:)` calls its completion exactly once, even when the
  surface was replaced, and writes output in 32 KiB slices.

The model also relies on `InMemoryTerminalSession`'s `suppressesPixelOnlyResizes`. Check that a new
copy still has it.

## Adapter rules

- **Byte order.** Session callbacks arrive on background threads and always hop with
  `DispatchQueue.main.async` (FIFO). Running one immediately could reorder keystrokes.
- **Surface lifetime.** `viewState.surface` is weak and is not the lifecycle authority: an old view
  can detach after its replacement attached and clear it. The adapter tracks a per-view generation.
- **Before attach.** `InMemoryTerminalSession.receive` silently drops data with no surface, so
  `feed` waits for a confirmed one. It buffers the bytes, unless the host set
  `onSurfaceAttachmentChanged`, in which case the host's replay replaces them.
- **Replay.** A replacement view (with that callback, also the first) waits for the host's snapshot
  (`replaceWithReplay(_:generation:)`). The generation stops a late snapshot landing in a newer
  surface.
- **Readiness.** A same-grid replacement may emit no resize, so after a view appears the model also
  polls `readViewportText()` (every 10 ms, up to 500 ms).
- **Focus** goes through AppKit (`TerminalFocusBridge`), not SwiftUI focus state. Every layout stays
  mounted, and SwiftUI discards programmatic focus in inactive parts of the hierarchy.
- **Model identity.** `TerminalSurfaceView` is keyed on the model because libghostty assigns the
  NSView delegate only in `makeNSView`; a reused view would stay wired to the old terminal.

## Hidden-terminal rendering

Hidden layouts and tabs stay mounted until cold parking drops them. `setRenderingActive` sets
Ghostty's surface visibility, which stops or restarts its display link.

- **Desired state plus retry, never fire-and-forget**: the view may not be in a window yet. A
  dropped reveal shows stale content; a dropped hide leaves a render loop competing for the GPU.
- **On reveal, set `needsLayout`, deferred.** Metal must not render inside an open SwiftUI layout
  transaction.

## Drops and links

- Drops register on the native view; there is no window overlay. Hidden surfaces reject them.
  Files insert as shell-escaped absolute paths.
- Images are capped at a 2000 px longest edge. JPEG stays JPEG; other re-encoded images become PNG.
  Copies go in a temporary drop directory, pruned after a day.
- Remote terminals upload dropped files to the host, up to `RemoteProtocol.uploadMaxBytes` (32 MiB).
- A plain ⌘-click opens a link, even under mouse capture. Only `http`, `https` and `mailto` open.

## Caveat

If CoreText can't find the chosen font, Ghostty silently uses its bundled one, with no diagnostic.
