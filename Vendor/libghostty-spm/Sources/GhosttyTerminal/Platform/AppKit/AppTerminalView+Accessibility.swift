//
//  AppTerminalView+Accessibility.swift
//  libghostty-spm
//
//  Shepherd: the surface draws with Metal, so it says itself what VoiceOver reads of it.
//

#if canImport(AppKit) && !canImport(UIKit)
    import AppKit

    /// The screen's text as VoiceOver last read it; storage lives on the view.
    struct AccessibilityTextState {
        var label = "Terminal"
        var text = ""
        var readAt: TimeInterval?
        /// How long one read answers VoiceOver's repeated questions, so each doesn't take the
        /// terminal's lock.
        static let reuse: TimeInterval = 0.3
    }

    extension AppTerminalView {
        /// The surface's name to VoiceOver.
        public var spokenName: String {
            get { accessibilityText.label }
            set { accessibilityText.label = newValue }
        }

        /// A hidden or parked surface stays out of the tree.
        override open func isAccessibilityElement() -> Bool {
            window != nil && surface != nil && core.isDisplayVisible
        }

        override open func accessibilityRole() -> NSAccessibility.Role? {
            .textArea
        }

        override open func accessibilityLabel() -> String? {
            accessibilityText.label
        }

        /// The visible rows, read only when asked.
        override open func accessibilityValue() -> Any? {
            guard case let .inMemory(session) = configuration.backend else { return "" }
            let now = ProcessInfo.processInfo.systemUptime
            if let readAt = accessibilityText.readAt, now - readAt < AccessibilityTextState.reuse {
                return accessibilityText.text
            }
            accessibilityText.text = session.readViewportText() ?? ""
            accessibilityText.readAt = now
            return accessibilityText.text
        }

        override open func accessibilitySelectedText() -> String? {
            selectionSnapshot()?.text
        }

        override open func isAccessibilityFocused() -> Bool {
            window?.firstResponder === self
        }
    }
#endif
