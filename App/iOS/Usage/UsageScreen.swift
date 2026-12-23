import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension MobileLayout {
    /// The phone's Usage (UsageA2-phone): cards 14 16 in, 14 apart, the chart 96 tall; a limit's label 48 wide and its figure 34.
    static let usageCardVertical: CGFloat = 14
    static let usageCardHorizontal: CGFloat = SH.Space.xl
    static let usageCardGap: CGFloat = 14
    static let usagePhoneChart: CGFloat = 96
    static let usageLimitLabel: CGFloat = 48
    static let usageLimitFigure: CGFloat = 34
    static let usageCostColumn: CGFloat = 64
    static let usageRowHeight: CGFloat = 34
    /// The iPad's page (UsageA2's layout in the content area): its chart 220 tall, the tables' fixed columns.
    static let usagePadChart: CGFloat = 220
    static let usagePadNumber: CGFloat = 72
    /// By harness on the iPad: the Mac's columns (name, a 120 gauge, tokens, cache hit, cost, then the limits).
    static let usagePadHarnessColumns: [SHTableColumns.Column] = [.flex(1), .fixed(120), .fixed(72), .fixed(72), .fixed(84), .flex(1.8)]
}

/// Usage on iPhone, iPad and iPhone Duo: every paired Mac's threads' spend. The phone stacks it in cards (UsageA2-phone); a
/// regular width draws the Mac's page (UsageA2) in the content area. Read on open and every minute while it shows.
struct UsageScreen: View {
    @Environment(MobileHosts.self) private var hosts
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var model = UsageDashboardModel()
    @State private var pricing: UsagePage.ModelRow?

    var body: some View {
        let state = UsageScreenState(model)
        ScrollView {
            VStack(alignment: .leading, spacing: MobileLayout.usageCardGap) {
                SHSegmentedPicker("Period", selection: Binding(get: { model.period }, set: { model.period = $0 }),
                                  options: [(.day, sizeClass == .regular ? "24 hours" : "24 h"), (.week, "7 days"), (.month, "30 days"),
                                            (.quarter, "90 days")])
                    .frame(maxWidth: sizeClass == .regular ? nil : .infinity)
                switch (state.phase, state.page) {
                case (_, let page?) where !page.isEmpty:
                    if sizeClass == .regular {
                        UsagePadBody(page: page, setPrice: { pricing = $0 }, clearPrice: clear)
                    } else {
                        UsagePhoneBody(page: page, setPrice: { pricing = $0 }, clearPrice: clear)
                    }
                case (_, let page?):
                    UsageCoverageNotes(coverage: page.coverage, short: sizeClass != .regular)
                    SHEmptyState(Text(page.emptyTitle), message: "Threads on every Mac this page reaches show here once they spend.")
                        .frame(maxWidth: .infinity)
                case (.failed(let why), nil):
                    SHEmptyState(Text("Couldn’t read usage"), message: why).frame(maxWidth: .infinity)
                default:
                    SHBusyLabel("Reading usage…").frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, SH.Space.xl)
            .padding(.bottom, SH.Space.xl)
        }
        .background(Color.sh.bgWindow)
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle("Usage")
        .navigationBarTitleDisplayMode(sizeClass == .regular ? .inline : .large)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if sizeClass == .regular {
                    Menu {
                        Button("All Harnesses") { model.harness = nil }
                        ForEach(state.harnesses, id: \.self) { harness in
                            Button(UsagePage.harnessTitle(harness)) { model.harness = harness }
                        }
                    } label: { SHPopupLabel(state.harness.map(UsagePage.harnessTitle) ?? "All harnesses") }
                }
                Menu {
                    Button("All Macs") { model.host = nil }
                    ForEach(state.hosts, id: \.id) { host in
                        Button(host.name) { model.host = host.id }
                    }
                } label: {
                    HStack(spacing: SH.Space.xs) {
                        Text(state.hosts.first { $0.id == state.host }?.name ?? "All Macs")
                        Image(systemName: "chevron.down").imageScale(.small)
                    }
                    .foregroundStyle(Color.sh.textPrimary)
                }
            }
        }
        .task(id: hostsKey) {
            model.hosts = usageHosts
            await model.run()
        }
        .refreshable { await model.reload() }
        .sheet(item: $pricing) { row in
            UsagePriceScreen(row: row, period: model.period) { price in try await model.setPrice(price, for: row.model) }
        }
    }

    private func clear(_ row: UsagePage.ModelRow) {
        Task { try? await model.setPrice(nil, for: row.model) }
    }

    private var usageHosts: [UsageHost] {
        hosts.hosts.map { host in
            UsageHost(id: host.id, name: host.name, client: host.connectedClient, capabilities: host.capabilities,
                      threads: host.state.agents.count)
        }
    }

    private var hostsKey: [String] {
        hosts.hosts.map { "\($0.id)|\($0.phase == .connected)|\($0.capabilities.count)|\($0.name)" }
    }
}

/// The screen's values, read once from its model.
private struct UsageScreenState {
    var page: UsagePage?
    var phase: UsageDashboardModel.Phase
    var harness: String?
    var harnesses: [String]
    var host: UUID?
    var hosts: [(id: UUID, name: String)]

    @MainActor init(_ model: UsageDashboardModel) {
        page = model.page
        phase = model.phase
        harness = model.harness
        harnesses = model.harnessChoices
        host = model.host
        hosts = model.hostChoices
    }
}

@MainActor
extension UsageTone {
    /// The harness's color: Pi in the primary text color, Kestrel in running blue, the rest tertiary.
    var color: Color {
        switch self {
        case .primary: Color.sh.textPrimary
        case .running: Color.sh.running
        case .tertiary: Color.sh.textTertiary
        }
    }
}

@MainActor
private func chartBars(_ page: UsagePage) -> [SHUsageBarChart.Bar] {
    page.bars.map { bar in
        .init(id: bar.id, segments: bar.segments.map { .init(color: $0.tone.color, fraction: $0.fraction) }, spoken: bar.spoken)
    }
}

private struct UsageCoverageNotes: View {
    let coverage: [UsageCoverage]
    let short: Bool

    var body: some View {
        ForEach(coverage, id: \.self) { line in
            HStack(spacing: SH.Space.s) {
                SHUsageDot(Color.sh.lantern)
                Text(short ? line.short : line.sentence)
            }
            .font(.shSans(SHUsageMetrics.fine))
            .foregroundStyle(Color.sh.textSecondary)
        }
    }
}

/// A lifted card.
private struct UsageCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.s) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, MobileLayout.usageCardVertical)
            .padding(.horizontal, MobileLayout.usageCardHorizontal)
            .shCard(lift: true)
    }
}

// MARK: iPhone

/// UsageA2-phone: the total with its chart, a card per harness with its limits, By model and By space.
private struct UsagePhoneBody: View {
    let page: UsagePage
    let setPrice: (UsagePage.ModelRow) -> Void
    let clearPrice: (UsagePage.ModelRow) -> Void

    var body: some View {
        let sh = Color.sh
        UsageCard {
            UsageCoverageNotes(coverage: page.coverage, short: true)
            Text(page.total)
                .font(.shSans(SHUsageMetrics.phoneTotal, .semibold))
                .foregroundStyle(sh.textPrimary)
                .monospacedDigit()
            Text(page.summary)
                .font(.shSans(SHUsageMetrics.fine))
                .foregroundStyle(sh.textTertiary)
            SHUsageBarChart(bars: chartBars(page), gap: SHUsageMetrics.phoneBarGap)
                .frame(height: MobileLayout.usagePhoneChart)
                .accessibilityLabel(page.chartTitle)
            HStack(spacing: SH.Space.l) {
                ForEach(page.legend) { item in
                    HStack(spacing: SH.Space.s) {
                        SHUsageDot(item.tone.color)
                        Text(item.title)
                    }
                }
            }
            .font(.shSans(SHUsageMetrics.fine))
            .foregroundStyle(sh.textSecondary)
        }
        ForEach(page.harnesses) { row in
            UsageCard {
                HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                    SHUsageDot(row.tone.color)
                    Text(row.title).fontWeight(.semibold).foregroundStyle(sh.textPrimary)
                    Spacer(minLength: SH.Space.s)
                    Text("\(row.tokens) tokens").font(.shSans(SHUsageMetrics.fine)).foregroundStyle(sh.textSecondary)
                    Text(row.cost).foregroundStyle(sh.textPrimary).monospacedDigit()
                        .frame(minWidth: MobileLayout.usageCostColumn, alignment: .trailing)
                }
                .font(.shSans(SHUsageMetrics.phoneRow))
                if let limits = row.limits {
                    Text(limits.line).font(.shSans(SHUsageMetrics.fine)).foregroundStyle(sh.textSecondary)
                    ForEach(limits.windows) { window in
                        HStack(spacing: SH.Space.m) {
                            Text(window.name).frame(width: MobileLayout.usageLimitLabel, alignment: .leading)
                            SHUsageLimitBar(fraction: window.fraction, hot: window.hot, width: nil)
                            Text(window.percent)
                                .foregroundStyle(window.hot ? sh.lanternText : sh.textPrimary)
                                .monospacedDigit()
                                .frame(width: MobileLayout.usageLimitFigure, alignment: .trailing)
                        }
                        .font(.shSans(SHUsageMetrics.fine))
                        .foregroundStyle(sh.textSecondary)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(window.name), \(window.percent) used")
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
        if !page.models.isEmpty {
            UsageCard {
                Text("By model").font(.shSans(SHUsageMetrics.phoneCardTitle, .semibold)).foregroundStyle(sh.textPrimary)
                ForEach(Array(page.models.enumerated()), id: \.element.id) { index, row in
                    VStack(spacing: 0) {
                        if index > 0 { SHHairline() }
                        HStack(spacing: SH.Space.m) {
                            Text(row.shortTitle)
                                .font(row.mono ? .shMono(SHUsageMetrics.statLabel) : .shSans(SHUsageMetrics.phoneRow))
                                .foregroundStyle(sh.textPrimary)
                                .lineLimit(1)
                            Spacer(minLength: SH.Space.s)
                            Text(row.tokens).font(.shSans(SHUsageMetrics.fine)).foregroundStyle(sh.textTertiary)
                            Group {
                                if let cost = row.cost {
                                    Text(cost).foregroundStyle(sh.textPrimary)
                                } else {
                                    Button("Set price") { setPrice(row) }.foregroundStyle(sh.running)
                                }
                            }
                            .font(.shSans(SHUsageMetrics.phoneRow))
                            .monospacedDigit()
                            .frame(minWidth: MobileLayout.usageCostColumn, alignment: .trailing)
                        }
                        .frame(minHeight: MobileLayout.usageRowHeight)
                        .contextMenu {
                            if row.model != UsageDashboard.summariesModel {
                                Button("Set Price…") { setPrice(row) }
                                if row.price != nil { Button("Clear Price") { clearPrice(row) } }
                            }
                        }
                    }
                }
            }
        }
        if !page.spaces.isEmpty {
            UsageCard {
                Text("By space").font(.shSans(SHUsageMetrics.phoneCardTitle, .semibold)).foregroundStyle(sh.textPrimary)
                ForEach(Array(page.spaces.enumerated()), id: \.element.id) { index, row in
                    VStack(spacing: 0) {
                        if index > 0 { SHHairline() }
                        HStack(spacing: SH.Space.m) {
                            Text(row.title).foregroundStyle(sh.textPrimary).lineLimit(1)
                            Spacer(minLength: SH.Space.s)
                            Text("\(row.threads) threads").font(.shSans(SHUsageMetrics.fine)).foregroundStyle(sh.textTertiary)
                            Text(row.cost).foregroundStyle(sh.textPrimary).monospacedDigit()
                                .frame(minWidth: MobileLayout.usageCostColumn, alignment: .trailing)
                        }
                        .font(.shSans(SHUsageMetrics.phoneRow))
                        .frame(minHeight: MobileLayout.usageRowHeight)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}

// MARK: iPad

/// UsageA2 in the iPad's content area: the tiles, Cost per day, By harness, and By model beside By space.
private struct UsagePadBody: View {
    let page: UsagePage
    let setPrice: (UsagePage.ModelRow) -> Void
    let clearPrice: (UsagePage.ModelRow) -> Void

    var body: some View {
        let sh = Color.sh
        UsageCoverageNotes(coverage: page.coverage, short: false)
        HStack(alignment: .top, spacing: SH.Space.xl) {
            ForEach(page.tiles) { tile in
                UsageCard {
                    Text(tile.title).font(.shSans(SHUsageMetrics.statLabel)).foregroundStyle(sh.textSecondary)
                    Text(tile.value).font(.shSans(SHUsageMetrics.statValue, .semibold)).foregroundStyle(sh.textPrimary).monospacedDigit()
                    Text(tile.detail ?? " ").font(.shSans(SHUsageMetrics.fine)).foregroundStyle(sh.textTertiary).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
        UsageCard {
            HStack(spacing: SH.Space.l) {
                Text(page.chartTitle).font(.shSans(SHUsageMetrics.panelTitle, .semibold)).foregroundStyle(sh.textPrimary)
                Spacer(minLength: 0)
                ForEach(page.legend) { item in
                    HStack(spacing: SH.Space.s) {
                        SHUsageDot(item.tone.color)
                        Text(item.title)
                    }
                    .font(.shSans(SHUsageMetrics.fine))
                    .foregroundStyle(sh.textSecondary)
                }
            }
            SHUsageBarChart(bars: chartBars(page), ticks: page.ticks, dates: page.dates)
                .frame(height: MobileLayout.usagePadChart)
        }
        UsageCard {
            Text("By harness").font(.shSans(SHUsageMetrics.panelTitle, .semibold)).foregroundStyle(sh.textPrimary)
            ForEach(page.harnesses) { row in
                VStack(spacing: 0) {
                    SHHairline()
                    SHTableColumns(MobileLayout.usagePadHarnessColumns, spacing: SH.Space.m) {
                        HStack(spacing: SH.Space.s) {
                            SHUsageDot(row.tone.color)
                            Text(row.title).foregroundStyle(sh.textPrimary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        SHMeter(fraction: row.share, height: SHUsageMetrics.gaugeHeight)
                        Text(row.tokens).foregroundStyle(sh.textSecondary).frame(maxWidth: .infinity, alignment: .trailing)
                        Text(row.cacheHit).foregroundStyle(sh.textSecondary).frame(maxWidth: .infinity, alignment: .trailing)
                        Text(row.cost).foregroundStyle(sh.textPrimary).frame(maxWidth: .infinity, alignment: .trailing)
                        HStack(spacing: SH.Space.s) {
                            if let limits = row.limits {
                                Text(limits.account).lineLimit(1)
                                ForEach(limits.windows) { window in
                                    Text(window.short)
                                    SHUsageLimitBar(fraction: window.fraction, hot: window.hot)
                                    Text(window.percent).foregroundStyle(window.hot ? sh.lanternText : sh.textSecondary)
                                }
                            } else {
                                Text("—")
                            }
                        }
                        .font(.shSans(SHUsageMetrics.fine))
                        .foregroundStyle(sh.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.shSans(SHUsageMetrics.row))
                    .monospacedDigit()
                    .lineLimit(1)
                    .frame(minHeight: MobileLayout.usageRowHeight + SH.Space.s)
                }
                .accessibilityElement(children: .combine)
            }
            if let footnote = page.footnote {
                Text(footnote).font(.shSans(SHUsageMetrics.fine)).foregroundStyle(sh.textSecondary)
            }
        }
        HStack(alignment: .top, spacing: SH.Space.xl) {
            UsageCard {
                Text("By model").font(.shSans(SHUsageMetrics.panelTitle, .semibold)).foregroundStyle(sh.textPrimary)
                ForEach(page.models) { row in
                    VStack(spacing: 0) {
                        SHHairline()
                        HStack(spacing: SH.Space.l) {
                            Text(row.title)
                                .font(row.mono ? .shMono(SHUsageMetrics.statLabel) : .shSans(SHUsageMetrics.row))
                                .foregroundStyle(sh.textPrimary)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(row.tokens).foregroundStyle(sh.textSecondary).frame(width: MobileLayout.usagePadNumber, alignment: .trailing)
                            Group {
                                if let cost = row.cost {
                                    Text(cost).foregroundStyle(sh.textPrimary)
                                } else {
                                    Button("Set price") { setPrice(row) }.foregroundStyle(sh.running)
                                }
                            }
                            .frame(width: MobileLayout.usagePadNumber, alignment: .trailing)
                        }
                        .font(.shSans(SHUsageMetrics.row))
                        .monospacedDigit()
                        .lineLimit(1)
                        .frame(minHeight: MobileLayout.usageRowHeight + SH.Space.xs)
                        .contextMenu {
                            if row.model != UsageDashboard.summariesModel {
                                Button("Set Price…") { setPrice(row) }
                                if row.price != nil { Button("Clear Price") { clearPrice(row) } }
                            }
                        }
                    }
                }
            }
            UsageCard {
                Text("By space").font(.shSans(SHUsageMetrics.panelTitle, .semibold)).foregroundStyle(sh.textPrimary)
                ForEach(page.spaces) { row in
                    VStack(spacing: 0) {
                        SHHairline()
                        HStack(spacing: SH.Space.l) {
                            Text(row.title).foregroundStyle(sh.textPrimary).frame(maxWidth: .infinity, alignment: .leading)
                            Text(row.threads).foregroundStyle(sh.textSecondary)
                            Text(row.cost).foregroundStyle(sh.textPrimary).frame(width: MobileLayout.usagePadNumber, alignment: .trailing)
                        }
                        .font(.shSans(SHUsageMetrics.row))
                        .monospacedDigit()
                        .lineLimit(1)
                        .frame(minHeight: MobileLayout.usageRowHeight + SH.Space.xs)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}

// MARK: Price

/// Price for a model (UsageA2-price) as a sheet: the four prices, what the period's tokens cost at them, Cancel and Save price.
private struct UsagePriceScreen: View {
    let row: UsagePage.ModelRow
    let period: UsagePeriod
    let save: (UsagePrice?) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var form = UsagePriceForm()
    @State private var saving = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(UsagePriceForm.explanation(hasPrice: row.cost != nil))
                        .font(.sh(.caption))
                        .foregroundStyle(Color.sh.textSecondary)
                }
                Section {
                    field("Input", text: $form.input, placeholder: "0.00")
                    field("Output", text: $form.output, placeholder: "0.00")
                    field("Cache read", text: $form.cacheRead, placeholder: "Same as input")
                    field("Cache write", text: $form.cacheWrite, placeholder: "Same as input")
                } header: {
                    Text("Dollars per million tokens")
                } footer: {
                    Text(problem ?? UsagePriceForm.preview(row.amount, price: form.price, period: period))
                        .foregroundStyle(problem == nil ? Color.sh.textSecondary : Color.sh.failed)
                }
            }
            .navigationTitle("Price for \(row.shortTitle)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save price") {
                        guard let price = form.price else { return }
                        saving = true
                        Task {
                            do {
                                try await save(price)
                                dismiss()
                            } catch {
                                problem = settingsProblem(error)
                                saving = false
                            }
                        }
                    }
                    .disabled(form.price == nil || saving)
                }
            }
            .onAppear { form = UsagePriceForm(row.price) }
        }
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        LabeledContent(label) {
            HStack(spacing: SH.Space.xs) {
                Text("$")
                TextField(label, text: text, prompt: Text(placeholder))
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .accessibilityLabel("\(label), dollars per million tokens")
            }
        }
    }
}
