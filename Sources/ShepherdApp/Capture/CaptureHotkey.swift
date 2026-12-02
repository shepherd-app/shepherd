import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

/// Screen capture's shortcut from any app (`ShortcutAction.screenCapture`). Both ⌘ keys is a
/// modifier-only gesture Carbon can't register, so it is read from the modifier bits: NSEvent's
/// `.flagsChanged` monitors (the local one always; the global one delivers only with
/// Accessibility), and while the global one can't, a cheap poll of the session's flags, which
/// needs no permission. An ordinary chord is a Carbon hot key, which needs none either. Nothing
/// runs while it is off (`register(nil)`).
@MainActor
final class CaptureHotkey {
    /// The shortcut was pressed.
    var onFire: (() -> Void)?

    /// About 30 a second: cheap, and a deliberate press of both keys lasts longer than a tick.
    static let pollInterval: TimeInterval = 1.0 / 30

    private(set) var chord: KeyChord?
    private var detector = BothCommandDetector()
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var poll: Timer?
    private var activation: NSObjectProtocol?
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    /// Watches for `chord`, or for nothing when it is nil. Calling it again replaces what was watched.
    func register(_ chord: KeyChord?) {
        guard chord != self.chord || (chord != nil && !isWatching) else { return }
        stop()
        self.chord = chord
        guard let chord else { return }
        if chord.isBothCommand { watchBothCommand() } else { registerHotKey(chord) }
    }

    private var isWatching: Bool { localMonitor != nil || hotKey != nil }

    private func stop() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil
        globalMonitor = nil
        poll?.invalidate()
        poll = nil
        if let activation { NotificationCenter.default.removeObserver(activation) }
        activation = nil
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        if let handler { RemoveEventHandler(handler) }
        handler = nil
        detector = BothCommandDetector()
    }

    // MARK: Both ⌘ keys

    private func watchBothCommand() {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.flags(UInt64(event.modifierFlags.rawValue)) }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.flags(UInt64(event.modifierFlags.rawValue)) }
        }
        updatePoll()
        // Accessibility granted or taken away while it runs: the poll follows.
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePoll() }
        }
    }

    /// The global monitor sees other apps' key events only with Accessibility; without it, poll.
    private func updatePoll() {
        let needsPoll = chord?.isBothCommand == true && !AXIsProcessTrusted()
        if needsPoll, poll == nil {
            let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.flags(CGEventSource.flagsState(.combinedSessionState).rawValue)
                }
            }
            timer.tolerance = Self.pollInterval / 2
            RunLoop.main.add(timer, forMode: .common)
            poll = timer
        } else if !needsPoll {
            poll?.invalidate()
            poll = nil
        }
    }

    private func flags(_ raw: UInt64) {
        if detector.update(flags: raw, at: ProcessInfo.processInfo.systemUptime) { onFire?() }
    }

    // MARK: A Carbon hot key

    private func registerHotKey(_ chord: KeyChord) {
        guard let code = CarbonKeyCode.code(for: chord.key) else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return noErr }
            let hotkey = Unmanaged<CaptureHotkey>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { hotkey.onFire?() }
            return noErr
        }, 1, &spec, context, &handler)
        var modifiers: UInt32 = 0
        if chord.command { modifiers |= UInt32(cmdKey) }
        if chord.shift { modifiers |= UInt32(shiftKey) }
        if chord.option { modifiers |= UInt32(optionKey) }
        if chord.control { modifiers |= UInt32(controlKey) }
        let id = EventHotKeyID(signature: OSType(0x5348_4350), id: 1) // "SHCP"
        RegisterEventHotKey(code, modifiers, id, GetApplicationEventTarget(), 0, &hotKey)
    }
}

/// The ANSI virtual key code for a `KeyChord` key token, for Carbon's `RegisterEventHotKey`.
enum CarbonKeyCode {
    static func code(for key: String) -> UInt32? {
        switch key {
        case "left": return 123
        case "right": return 124
        case "down": return 125
        case "up": return 126
        case "return": return 36
        case "tab": return 48
        default: break
        }
        guard key.count == 1, let character = key.first else { return nil }
        return table[character]
    }

    private static let table: [Character: UInt32] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    ]
}

/// Esc and ⌘Z while recording, from a key event tap: only with Accessibility. The two keys are
/// taken (the app underneath never sees them); every other key passes. A chord with ⌘ or ⌃ is
/// also told to `onShortcut` for the timeline; plain typing never is (`CaptureKeyName`).
@MainActor
final class CaptureKeyTap {
    var onEscape: (() -> Void)?
    var onUndo: (() -> Void)?
    var onShortcut: ((String) -> Void)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    static var available: Bool { AXIsProcessTrusted() }

    func start() {
        guard tap == nil, Self.available else { return }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: { _, type, event, context in
            guard type == .keyDown, let context else {
                return Unmanaged.passUnretained(event)
            }
            let keyTap = Unmanaged<CaptureKeyTap>.fromOpaque(context).takeUnretainedValue()
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let mods = event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
            if code == Int64(kVK_Escape), mods.isEmpty {
                MainActor.assumeIsolated { keyTap.onEscape?() }
                return nil
            }
            if code == Int64(kVK_ANSI_Z), mods == .maskCommand {
                MainActor.assumeIsolated { keyTap.onUndo?() }
                return nil
            }
            if let name = CaptureKeyName.name(keyCode: Int(code), command: mods.contains(.maskCommand), shift: mods.contains(.maskShift),
                                              option: mods.contains(.maskAlternate), control: mods.contains(.maskControl)) {
                MainActor.assumeIsolated { keyTap.onShortcut?(name) }
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: context) else { return }
        tap = port
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.source = source
        CGEvent.tapEnable(tap: port, enable: true)
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
    }
}
