import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Home's rows and cards: `FleetModel`'s plain values drawn with ShepherdUI's list parts. Each
// row view compares equal on its values, so a poll that changes one thread redraws one row.

extension FleetRef {
    var agentRef: AgentRef { AgentRef(host: host, agent: agent) }
}

extension AgentRef {
    var fleetRef: FleetRef { FleetRef(host: host, agent: agent) }
}

extension FleetClock {
    var rowClock: SHRowClock {
        switch self {
        case .elapsed(let since): .elapsed(since: Date(milliseconds: since))
        case .ago(let at): .ago(Date(milliseconds: at))
        }
    }
}

extension String {
    /// "needs you" as "Needs you": the first letter alone.
    var sentenceCased: String { prefix(1).uppercased() + dropFirst() }
}

extension Date {
    init(milliseconds: Double) { self.init(timeIntervalSince1970: milliseconds / 1000) }
}

extension FleetAttention {
    /// Where Open goes: the thread.
    var route: MobileRoute { .thread(ref.agentRef) }

    var leading: SHListRow.Leading {
        switch origin {
        case .thread, .project: .state(.attention)
        case .automation: .symbol("bolt", .attention)
        }
    }

    /// What kind of thing asks, for "Where it came from".
    var kind: String {
        switch origin {
        case .thread: "A thread"
        case .automation(let name): "A run of the automation \(name)"
        case .project: "A Project's thread"
        }
    }

    /// What asks, in iPadOverview's cards: the thread, and for an automation's run that it is one.
    var overviewOrigin: String {
        switch origin {
        case .thread, .project: thread
        case .automation: "\(thread) · automation"
        }
    }

    /// The origin glyph of an automation's run; a thread has none.
    var symbol: String? {
        switch origin {
        case .thread, .project: nil
        case .automation: "bolt"
        }
    }
}

extension FleetHostCard {
    /// The connection as a status: done while connected, running while connecting.
    var state: AgentState {
        phase.isConnected ? .done : phase == .connecting ? .running : .failed
    }
}

extension FleetThreadRow {
    /// Where a row opens: a design's row its design, any other its thread.
    var route: MobileRoute {
        if let design { return .designs(.design(HostDesignRef(host: ref.host, design: design.id))) }
        return .thread(ref.agentRef)
    }
}

/// A Needs you card with the answers that fit in place, and Open.
struct AttentionCard: View {
    let item: FleetAttention
    let busy: Bool
    let failure: String?
    var selected = false
    /// A card chosen in the iPad inbox answers in its detail, not here.
    var answers = true
    /// The iPad overview's card (iPadOverview); the phone's, also shown on the Duo, is MobileInbox's.
    var overview = false
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @Environment(MobileProjects.self) private var projects

    var body: some View {
        // The phone's card (MobileInbox) is the thread, where it came from ("A thread"), the
        // question and its message; the iPad overview's (iPadOverview) is what asks, the question's
        // title and its text, and its list's items (iPadInbox) the thread, the question, where from.
        let overview = self.overview && answers
        let origin = item.originLabel
        SHAttentionCard(symbol: item.symbol, origin: overview ? item.overviewOrigin : origin, title: overview ? item.question : item.title,
                        question: overview ? (item.message ?? "") : item.question, message: overview ? nil : answers ? item.message : nil,
                        since: item.since.map(Date.init(milliseconds:)), host: nil,
                        selected: selected, style: !answers ? .item : overview ? .overview : .card,
                        link: answers && !overview ? ("Open thread", { navigator.open(projects.route(item)) }) : nil) {
            if answers {
                AttentionReplies(item: item, busy: busy, size: overview ? .l : .m, ink: overview)
                if overview {
                    Button("Open thread") { navigator.open(projects.route(item)) }
                        .buttonStyle(.sh(.ghost, size: .l))
                        .accessibilityLabel("Open \(item.thread)")
                }
            }
            if let failure {
                Text(failure).shText(.caption).foregroundStyle(Color.sh.failed)
            }
        }
    }
}

/// The answers a question takes in place: its options, or Yes and No. The asker's pick (the
/// first) is primary: it leads a card's answers, and in a trailing foot (`pickLast`, the iPad
/// inbox's) it comes last, nearest the edge.
struct AttentionReplies: View {
    let item: FleetAttention
    let busy: Bool
    var size: SHButtonStyle.Size = .m
    var pickLast = false
    /// The asker's pick in ink, the rest as plain text (iPadOverview); the phone's answers are all pills (MobileInbox).
    var ink = false
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let feed = HomeFeed.of(hosts)
        switch item.reply {
        case .choose(let options):
            let ordered = Array(options.enumerated())
            ForEach(pickLast ? ordered.reversed() : ordered, id: \.offset) { index, option in
                Button(option) { Task { await feed.choose(item, option) } }
                    .buttonStyle(.sh(index == 0 ? (ink || pickLast ? .primary : .secondary) : (ink ? .ghost : .secondary), size: size))
                    .disabled(busy)
            }
        case .confirm:
            if pickLast { no(feed) }
            Button("Yes") { Task { await feed.answer(item, .confirm(value: true)) } }
                .buttonStyle(.sh(ink || pickLast ? .primary : .secondary, size: size)).disabled(busy)
            if !pickLast { no(feed) }
        case .open:
            EmptyView()
        }
    }

    private func no(_ feed: HomeFeed) -> some View {
        Button("No") { Task { await feed.answer(item, .confirm(value: false)) } }
            .buttonStyle(.sh(ink ? .ghost : .secondary, size: size)).disabled(busy)
    }
}

/// What a question is about (the command a confirm would run), whole and selectable.
struct AttentionMessage: View {
    let message: String

    init(_ message: String) { self.message = message }

    var body: some View {
        Text(message).shText(.code).foregroundStyle(Color.sh.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(SH.Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .shCard(radius: SHListMetrics.cardRadius, fill: Color.sh.bgSunken)
    }
}

/// Under a Needs you row on the phone's Home: the question and its answers, as the iPad overview answers in place. Nothing where the
/// answer needs the thread (typed words, a long list).
struct HomeAnswer: View {
    let ref: FleetRef
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let feed = HomeFeed.of(hosts)
        if let item = feed.model.needsYou.first(where: { $0.ref == ref }), item.reply != .open {
            VStack(alignment: .leading, spacing: SH.Space.m) {
                Text(item.question).shText(.body).foregroundStyle(Color.sh.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                // What is being approved: never an answer without it.
                if let message = item.message { AttentionMessage(message) }
                SHWrapStack(spacing: SH.Space.m, lineSpacing: SH.Space.m) {
                    AttentionReplies(item: item, busy: feed.answering.contains(item.id))
                }
                if let failure = feed.failures[item.id] {
                    Text(failure).shText(.caption).foregroundStyle(Color.sh.failed)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, SH.Space.xl)
            .padding(.bottom, SH.Space.l)
            .accessibilityElement(children: .contain)
        }
    }
}

/// The hosts that are not connected, one `HostNotice` each in a card: Home's first section, and the iPad overview's top.
struct HostNotices: View {
    let cards: [FleetHostCard]

    var body: some View {
        if !cards.isEmpty {
            SHListCard {
                ForEach(cards) { card in HostNotice(card: card).equatable() }
            }
        }
    }
}

/// A host that is not connected, on Home: its name, why, and Retry.
struct HostNotice: View, Equatable {
    let card: FleetHostCard
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.dynamicTypeSize) private var typeSize

    static func == (a: HostNotice, b: HostNotice) -> Bool { a.card == b.card }

    var body: some View {
        // DuoClosedHome: the name and why in words, Retry as plain text at the top right.
        HStack(alignment: .top, spacing: SH.Space.l) {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(card.name).font(.sh(.ui)).foregroundStyle(Color.sh.textPrimary).lineLimit(2)
                Text(card.summary).font(.sh(.caption)).shShimmer(active: card.phase == .connecting || card.retrying)
                    .foregroundStyle(Color.sh.textSecondary).lineLimit(3)
                // At accessibility sizes Retry drops under the name rather than squeezing it.
                if typeSize.isAccessibilitySize { retry.padding(.top, SH.Space.xs) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !typeSize.isAccessibilitySize { retry }
        }
        .padding(.horizontal, SHListMetrics.rowInset)
        .padding(.vertical, SHListMetrics.rowPadding)
        .frame(minHeight: SHListMetrics.twoLineRowHeight)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var retry: some View {
        if card.needsPairing || card.canRetry {
            Button {
                if card.needsPairing { navigator.present(.settings(.host(nil))) }
                else { hosts.retry(card.id) }
            } label: {
                Text(card.needsPairing ? "Add a Mac" : "Retry")
                    .frame(minWidth: SH.Height.touch, minHeight: SH.Height.touch, alignment: .topTrailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).font(.sh(.ui)).foregroundStyle(Color.sh.textPrimary)
            .accessibilityLabel(card.needsPairing ? "Add \(card.name) again with a code" : "Retry \(card.name)")
        }
    }
}
