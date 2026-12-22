import AppKit
import ApplicationServices
import CoreGraphics

/// What happens on the recorded screen while a capture runs: clicks and scrolls from a global
/// `NSEvent` monitor (no permission needed), the front app and window every half second, and the
/// shortcuts the key tap passes on (`CaptureKeyTap`, only with Accessibility). Times come from
/// `CaptureClock`, like the video's. With Accessibility, a click also names the element under it
/// (its title or description) when `CaptureAXPolicy` finds nothing editable or secret around it.
@MainActor
final class CaptureEventLog {
    private(set) var events: [CaptureEvent] = []
    private var monitor: Any?
    private var poll: Timer?
    private var scrolls = CaptureScrollCoalescer()
    private var front: CaptureShot.Front?
    private var start: TimeInterval = 0
    private var screenFrame: CGRect = .zero
    private var displayOrigin: CGPoint = .zero
    private var hiding: Set<CGWindowID> = []
    /// Bumped by every recording: a label that answers late belongs to the recording it was asked in.
    private(set) var generation = 0
    /// Each event's id, never reused, so a late label finds its own click.
    private var nextID = 0

    static let frontInterval: TimeInterval = 0.5

    /// A new recording's empty log.
    func reset() {
        generation += 1
        events = []
        scrolls = CaptureScrollCoalescer()
    }

    /// Adds `event` with a fresh id; returns the id.
    @discardableResult
    func record(_ event: CaptureEvent) -> Int {
        nextID += 1
        var event = event
        event.id = nextID
        events.append(event)
        return nextID
    }

    /// A click's element name, applied only when it is still that recording and that click.
    func applyLabel(_ label: String, to id: Int, generation: Int) {
        guard generation == self.generation, let index = events.firstIndex(where: { $0.id == id }), events[index].kind == .click else { return }
        events[index].text = label
    }

    func begin(screen: NSScreen, display: CGDirectDisplayID?, startedAt: TimeInterval) {
        stop()
        reset()
        front = nil
        start = startedAt
        screenFrame = screen.frame
        displayOrigin = display.map { CGDisplayBounds($0).origin } ?? .zero
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        let timer = Timer(timeInterval: Self.frontInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkFront() }
        }
        timer.tolerance = Self.frontInterval / 4
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
        checkFront()
    }

    /// The capture's own panels: never a click's window.
    func hide(_ windows: Set<CGWindowID>) { hiding = windows }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        poll?.invalidate()
        poll = nil
    }

    func elapsed() -> TimeInterval { max(0, CaptureClock.now() - start) }

    /// A ⌘ or ⌃ chord from the key tap.
    func shortcut(_ name: String) {
        record(CaptureEvent(at: elapsed(), kind: .key, text: name, app: front?.app))
    }

    // MARK: Pointer

    private func handle(_ event: NSEvent) {
        let global = NSEvent.mouseLocation
        guard screenFrame.contains(global) else { return }
        let point = CaptureMapping.local(global, screenFrame: screenFrame)
        let at = elapsed()
        switch event.type {
        case .scrollWheel:
            guard let direction = scrolls.add(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, at: at) else { return }
            let hit = window(at: point)
            record(CaptureEvent(at: at, kind: .scroll, x: point.x, y: point.y, text: direction, app: hit?.app, window: hit?.rect))
        default:
            let button: String? = switch event.type {
            case .rightMouseDown: "right"
            case .otherMouseDown: "middle"
            default: nil
            }
            let hit = window(at: point)
            let id = record(CaptureEvent(at: at, kind: .click, x: point.x, y: point.y, button: button, app: hit?.app, window: hit?.rect))
            nameClick(id, at: point)
        }
    }

    /// The top ordinary window under `point` (the screen's points), as the screen's points, and its app.
    func window(at point: CGPoint) -> (rect: CaptureRect, app: String?)? {
        let global = CGPoint(x: point.x + displayOrigin.x, y: point.y + displayOrigin.y)
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let number = info[kCGWindowNumber as String] as? Int, !hiding.contains(CGWindowID(number)),
                  let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }),
                  bounds.contains(global) else { continue }
            let local = bounds.offsetBy(dx: -displayOrigin.x, dy: -displayOrigin.y)
            return (CaptureRect(local), info[kCGWindowOwnerName as String] as? String)
        }
        return nil
    }

    /// With Accessibility, the clicked element's title or description, filled in when it answers,
    /// on that click of that recording only.
    private func nameClick(_ id: Int, at point: CGPoint) {
        guard AXIsProcessTrusted() else { return }
        let global = CGPoint(x: point.x + displayOrigin.x, y: point.y + displayOrigin.y)
        let generation = generation
        Task.detached(priority: .utility) {
            guard let label = Self.elementLabel(at: global) else { return }
            await MainActor.run { [weak self] in self?.applyLabel(label, to: id, generation: generation) }
        }
    }

    nonisolated static let labelLength = 60

    /// The clicked element's title or description (or its parent's), read only when
    /// `CaptureAXPolicy` allows it for the element and every ancestor up to its app.
    nonisolated static func elementLabel(at point: CGPoint) -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success, let element else { return nil }
        var chain: [AXUIElement] = [element]
        var nodes: [CaptureAXPolicy.Node] = []
        var complete = false
        while let current = chain.last, nodes.count < CaptureAXPolicy.maxDepth {
            nodes.append(CaptureAXPolicy.Node(role: string(current, kAXRoleAttribute), subrole: string(current, kAXSubroleAttribute),
                                              editableAncestor: has(current, "AXEditableAncestor")))
            guard let parent = parent(of: current) else {
                complete = true
                break
            }
            chain.append(parent)
        }
        guard CaptureAXPolicy.mayRead(nodes, complete: complete) else { return nil }
        for current in chain.prefix(2) {
            for attribute in [kAXTitleAttribute, kAXDescriptionAttribute] {
                if let text = string(current, attribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    return String(text.replacingOccurrences(of: "\n", with: " ").prefix(labelLength))
                }
            }
        }
        return nil
    }

    nonisolated private static func parent(of element: AXUIElement) -> AXUIElement? {
        var parent: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
              let next = parent, CFGetTypeID(next) == AXUIElementGetTypeID() else { return nil }
        return (next as! AXUIElement)
    }

    nonisolated private static func has(_ element: AXUIElement, _ attribute: String) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success && value != nil
    }

    nonisolated private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    // MARK: Front window

    private func checkFront() {
        let now = CaptureShot.front()
        guard now != front else { return }
        front = now
        guard now.app != nil || now.window != nil else { return }
        let rect = now.bounds.map { CaptureRect($0.offsetBy(dx: -displayOrigin.x, dy: -displayOrigin.y)) }
        record(CaptureEvent(at: elapsed(), kind: .front, text: now.window, app: now.app, window: rect))
    }
}

extension CaptureShot {
    /// The app in front, its front window's title (Screen Recording lets Shepherd read titles) and
    /// bounds (global, top-left origin).
    struct Front: Equatable {
        var app: String?
        var bundleID: String?
        var window: String?
        var bounds: CGRect?

        static func == (a: Front, b: Front) -> Bool { a.app == b.app && a.window == b.window }
    }

    static func front() -> Front {
        guard let app = NSWorkspace.shared.frontmostApplication else { return Front() }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let info = windows.first {
            ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0
        }
        let title = info?[kCGWindowName as String] as? String
        let bounds = (info?[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        return Front(app: app.localizedName, bundleID: app.bundleIdentifier, window: title?.isEmpty == false ? title : nil, bounds: bounds)
    }
}

/// When a clicked element's name may be read: fail closed. Only when the element and every
/// ancestor up to its app answered with a role known not to hold typing, none is a secure or
/// search field, none sits in editable web content, and the walk reached the top.
enum CaptureAXPolicy {
    struct Node: Equatable, Sendable {
        var role: String?
        var subrole: String?
        var editableAncestor = false
    }

    /// Deeper than this, the walk gives up and nothing is read.
    static let maxDepth = 32

    static let readable: Set<String> = [
        "AXApplication", "AXWindow", "AXSheet", "AXDrawer", "AXPopover", "AXGroup", "AXScrollArea", "AXScrollBar", "AXSplitGroup",
        "AXSplitter", "AXToolbar", "AXTabGroup", "AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton",
        "AXRadioGroup", "AXDisclosureTriangle", "AXLink", "AXImage", "AXStaticText", "AXHeading", "AXMenuBar", "AXMenuBarItem",
        "AXMenu", "AXMenuItem", "AXList", "AXOutline", "AXTable", "AXRow", "AXCell", "AXColumn", "AXBrowser", "AXWebArea",
        "AXLayoutArea", "AXLayoutItem", "AXValueIndicator", "AXSlider", "AXProgressIndicator", "AXLevelIndicator",
        "AXBusyIndicator", "AXIncrementor", "AXDockItem", "AXGrid", "AXHelpTag", "AXColorWell", "AXGrowArea", "AXMatte",
    ]
    static let secretSubroles: Set<String> = ["AXSecureTextField", "AXSearchField"]

    static func mayRead(_ chain: [Node], complete: Bool) -> Bool {
        guard complete, !chain.isEmpty else { return false }
        return chain.allSatisfy { node in
            guard let role = node.role, readable.contains(role) else { return false }
            if let subrole = node.subrole, secretSubroles.contains(subrole) { return false }
            return !node.editableAncestor
        }
    }
}
