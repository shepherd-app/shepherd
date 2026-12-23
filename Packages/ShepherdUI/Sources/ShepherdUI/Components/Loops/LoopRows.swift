import SwiftUI

// Goal loops' rows (LoopCycle, LoopPick, LoopJournal, LoopsList): a suggestion with its evidence
// and what you can do about it, an option to pick, a journal entry, a lesson, and the day's
// digest. Plain values in; what a click does is the caller's.

/// How a short phrase reads: quiet, ordinary, a control you can use, or waiting on you.
public enum LoopPhraseTone: Equatable, Sendable {
    case quiet, normal, action, attention, failed

    @MainActor var color: Color {
        switch self {
        case .quiet: Color.sh.textTertiary
        case .normal: Color.sh.textSecondary
        case .action: Color.sh.textPrimary
        case .attention: Color.sh.lanternText
        case .failed: Color.sh.failed
        }
    }
}

/// One suggestion in a cycle: its number, title, why (the expected impact), the evidence in
/// quiet type, and at the trailing edge how it stands ("3 options" / "Pick one", "Explore" /
/// "Not solved yet", "Dismissed" / its reason). A dismissed one is dimmed.
public struct LoopSuggestionRow: View {
    let number: Int
    let title: String
    let detail: String
    let evidence: String?
    let status: String
    let statusTone: LoopPhraseTone
    let note: String?
    let dimmed: Bool
    /// The status is a button (Explore, the options' count).
    let act: (() -> Void)?
    let dismiss: (() -> Void)?

    public init(number: Int, title: String, detail: String, evidence: String? = nil, status: String,
                statusTone: LoopPhraseTone = .normal, note: String? = nil, dimmed: Bool = false,
                act: (() -> Void)? = nil, dismiss: (() -> Void)? = nil) {
        self.number = number
        self.title = title
        self.detail = detail
        self.evidence = evidence
        self.status = status
        self.statusTone = statusTone
        self.note = note
        self.dimmed = dimmed
        self.act = act
        self.dismiss = dismiss
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text("\(number)")
                .font(.sh(.ui, weight: .regular))
                .foregroundStyle(Color.sh.textTertiary)
                .frame(width: SHLoopMetrics.numberColumn, alignment: .leading)
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                Text(title)
                    .font(.sh(.body, weight: .medium))
                    .foregroundStyle(dimmed ? Color.sh.textSecondary : Color.sh.textPrimary)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.sh(.ui, weight: .regular))
                        .foregroundStyle(Color.sh.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let evidence, !evidence.isEmpty {
                    Text(evidence)
                        .font(.sh(.caption))
                        .foregroundStyle(Color.sh.textTertiary)
                        .lineLimit(2)
                        .padding(.top, SH.Space.xxs)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if let act {
                    Button(action: act) { trailing.shTouchTarget(height: note == nil ? SH.Space.xl : SH.Space.xxxl) }
                        .buttonStyle(.shLink(color: statusTone.color, font: .sh(.ui, weight: .medium)))
                } else {
                    trailing.font(.sh(.ui, weight: .regular)).foregroundStyle(statusTone.color)
                }
            }
            .padding(.leading, SH.Space.xl)
        }
        .padding(.vertical, SH.Space.l)
        .contentShape(Rectangle())
        .contextMenu {
            if let act { Button(status, action: act) }
            if let dismiss { Button("Dismiss Suggestion…", action: dismiss) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel([title, detail, status, note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityActions {
            if let dismiss { Button("Dismiss Suggestion…", action: dismiss) }
        }
    }

    /// How it stands over its note, one target when it is a button: its font and color come from whichever it is.
    private var trailing: some View {
        VStack(alignment: .trailing, spacing: SH.Space.xs) {
            Text(status)
            if let note {
                Text(note)
                    .font(.sh(.caption))
                    .foregroundStyle(Color.sh.textTertiary)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
            }
        }
    }
}

/// An option's fact: "Scope · 3 files, about 120 lines".
public struct LoopFact: Equatable, Sendable, Identifiable {
    public var label: String
    public var value: String
    public var id: String { label }

    public init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }
}

/// One option in the pick sheet (LoopPick): a radio and "B · In-memory cache, 10-minute TTL",
/// "Recommended" beside the recommended one, its summary, + and − lines, its facts, and a
/// mockup's link when it changes UI. The chosen card has a strong ring.
public struct LoopOptionCard: View {
    let letter: String
    let title: String
    let summary: String
    let pros: [String]
    let cons: [String]
    let facts: [LoopFact]
    let recommended: Bool
    let selected: Bool
    /// The mockup's name ("Checkout total") and what opens it.
    let mockup: String?
    let openMockup: (() -> Void)?
    let select: () -> Void

    public init(letter: String, title: String, summary: String, pros: [String] = [], cons: [String] = [], facts: [LoopFact] = [],
                recommended: Bool = false, selected: Bool, mockup: String? = nil, openMockup: (() -> Void)? = nil,
                select: @escaping () -> Void) {
        self.letter = letter
        self.title = title
        self.summary = summary
        self.pros = pros
        self.cons = cons
        self.facts = facts
        self.recommended = recommended
        self.selected = selected
        self.mockup = mockup
        self.openMockup = openMockup
        self.select = select
    }

    public var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: SH.Space.l) {
                HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                    LoopRadio(on: selected)
                    Text("\(letter) · \(title)")
                        .font(.sh(.body, weight: .semibold))
                        .foregroundStyle(Color.sh.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if recommended {
                        Text("Recommended").font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                    }
                }
                if !summary.isEmpty {
                    Text(summary)
                        .font(.sh(.body))
                        .foregroundStyle(Color.sh.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !pros.isEmpty || !cons.isEmpty {
                    VStack(alignment: .leading, spacing: SH.Space.xs) {
                        ForEach(Array(pros.enumerated()), id: \.offset) { _, line in point("+", line) }
                        ForEach(Array(cons.enumerated()), id: \.offset) { _, line in point("\u{2013}", line) }
                    }
                }
                if !facts.isEmpty {
                    VStack(alignment: .leading, spacing: SH.Space.s) {
                        ForEach(facts) { fact in
                            HStack(alignment: .firstTextBaseline, spacing: SH.Space.l) {
                                Text(fact.label).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                                    .frame(width: SHLoopMetrics.factLabel, alignment: .leading)
                                Text(fact.value).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textPrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                if let mockup {
                    HStack {
                        Text("Mockup · \(mockup)").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                        Spacer(minLength: SH.Space.m)
                        if let openMockup {
                            Button("Open design", action: openMockup)
                                .buttonStyle(.shLink(color: Color.sh.textPrimary, font: .sh(.caption, weight: .medium)))
                        }
                    }
                    .padding(SH.Space.l)
                    .background(Color.sh.bgHover, in: RoundedRectangle(cornerRadius: SH.Radius.m))
                }
            }
            .padding(SH.Space.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SHLoopMetrics.optionRadius))
        .overlay {
            RoundedRectangle(cornerRadius: SHLoopMetrics.optionRadius)
                .strokeBorder(selected ? Color.sh.textPrimary : Color.sh.lineSubtle,
                              lineWidth: selected ? SHLoopMetrics.optionRing : 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Option \(letter), \(title)\(recommended ? ", recommended" : "")")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func point(_ sign: String, _ line: String) -> some View {
        Text("\(sign) \(line)")
            .font(.sh(.ui, weight: .regular))
            .foregroundStyle(Color.sh.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// An option as a compact row (a narrow pick list): its radio, "B · In-memory cache", the summary
/// on a line under it, its facts in quiet type ("3 files · low risk · −70 to −90 ms"), and
/// "Recommended".
public struct LoopOptionRow: View {
    let letter: String
    let title: String
    let summary: String
    let facts: String?
    let recommended: Bool
    let selected: Bool
    let select: () -> Void

    public init(letter: String, title: String, summary: String, facts: String? = nil, recommended: Bool = false, selected: Bool,
                select: @escaping () -> Void) {
        self.letter = letter
        self.title = title
        self.summary = summary
        self.facts = facts
        self.recommended = recommended
        self.selected = selected
        self.select = select
    }

    public var body: some View {
        Button(action: select) {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                LoopRadio(on: selected)
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    // "Recommended" takes its room from the title's line only, so the facts under it keep the row's width.
                    HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                        Text("\(letter) · \(title)").font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if recommended { Text("Recommended").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary) }
                    }
                    if !summary.isEmpty {
                        Text(summary).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).lineLimit(2)
                    }
                    if let facts, !facts.isEmpty {
                        Text(facts).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, SH.Space.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Option \(letter), \(title)\(recommended ? ", recommended" : "")")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// The pick's radio: a ring, filled with a dot when chosen.
struct LoopRadio: View {
    let on: Bool

    var body: some View {
        Circle()
            .fill(on ? Color.sh.textPrimary : Color.sh.bgRaised)
            .overlay(Circle().strokeBorder(on ? Color.sh.textPrimary : Color.sh.lineStrong, lineWidth: 1))
            .overlay(Circle().fill(Color.sh.bgRaised).frame(width: SHLoopMetrics.radioDot, height: SHLoopMetrics.radioDot).opacity(on ? 1 : 0))
            .frame(width: SHLoopMetrics.radio, height: SHLoopMetrics.radio)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + SH.Space.xs }
            .accessibilityHidden(true)
    }
}

/// One journal entry (LoopJournal, the cycle page's Journal column): its leading column ("Today"
/// over "09:15", or "Cycle 6"), what happened, and a quiet line under it. Its menu pins or deletes it.
public struct LoopJournalRow: View {
    let leading: String
    let leadingDetail: String?
    let title: String
    let detail: String?
    let leadingWidth: CGFloat
    let pinned: Bool
    let pin: (() -> Void)?
    let delete: (() -> Void)?

    public init(leading: String, leadingDetail: String? = nil, title: String, detail: String? = nil,
                leadingWidth: CGFloat = SHLoopMetrics.dayColumn, pinned: Bool = false,
                pin: (() -> Void)? = nil, delete: (() -> Void)? = nil) {
        self.leading = leading
        self.leadingDetail = leadingDetail
        self.title = title
        self.detail = detail
        self.leadingWidth = leadingWidth
        self.pinned = pinned
        self.pin = pin
        self.delete = delete
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: SH.Space.l) {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(leading)
                if let leadingDetail { Text(leadingDetail) }
            }
            .font(.sh(.ui, weight: .regular))
            .foregroundStyle(Color.sh.textTertiary)
            .frame(width: leadingWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(title)
                    .font(.sh(.ui, weight: .regular))
                    .foregroundStyle(Color.sh.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.sh(.ui, weight: .regular))
                        .foregroundStyle(Color.sh.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, SH.Space.m)
        .contentShape(Rectangle())
        .contextMenu {
            if let pin { Button(pinned ? "Unpin" : "Pin to Every Step", action: pin) }
            if let delete { Button("Delete Entry", role: .destructive, action: delete) }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A lesson or a pinned note (the Lessons column, the cycle page's pinned note): a quiet caption
/// ("Pinned by you", "Cycle 6 · helped, −38 ms") over its text, on the hover fill.
public struct LoopLessonCard: View {
    let caption: String
    let text: String

    public init(caption: String, text: String) {
        self.caption = caption
        self.text = text
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.s) {
            Text(caption).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
            Text(text)
                .font(.sh(.body))
                .foregroundStyle(Color.sh.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(SH.Space.l + SH.Space.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.sh.bgHover, in: RoundedRectangle(cornerRadius: SH.Radius.l))
        .accessibilityElement(children: .combine)
    }
}

/// One loop in the day's digest: its name, and "418 → 412 ms" with what waits ("pick waits") after it.
public struct LoopDigestItem: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var line: String
    public var note: String?
    public var noteAttention: Bool

    public init(id: String, name: String, line: String, note: String? = nil, noteAttention: Bool = false) {
        self.id = id
        self.name = name
        self.line = line
        self.note = note
        self.noteAttention = noteAttention
    }
}

/// The digest at the top of the Loops page (LoopsList): "Today · Digest at 09:00 · since
/// yesterday", Open digest at the trailing edge, and a column per loop.
public struct LoopDigestStrip: View {
    let title: String
    let subtitle: String
    let items: [LoopDigestItem]
    let open: (() -> Void)?

    public init(title: String = "Today", subtitle: String, items: [LoopDigestItem], open: (() -> Void)? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.items = items
        self.open = open
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.l) {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                Text(title).font(.sh(.body, weight: .semibold)).foregroundStyle(Color.sh.textPrimary)
                Text(subtitle).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                Spacer(minLength: SH.Space.m)
                if let open {
                    Button("Open digest", action: open)
                        .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .sh(.ui, weight: .regular)))
                }
            }
            HStack(alignment: .top, spacing: SH.Space.xl) {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: SH.Space.xxs) {
                        Text(item.name).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary).lineLimit(1)
                        (Text(item.line).foregroundStyle(Color.sh.textSecondary)
                            + Text(item.note.map { " · " + $0 } ?? "")
                                .foregroundStyle(item.noteAttention ? Color.sh.lanternText : Color.sh.textSecondary))
                            .font(.sh(.ui, weight: .regular))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(.vertical, SH.Space.l)
        .accessibilityElement(children: .contain)
    }
}
