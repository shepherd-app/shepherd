import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdViews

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
    /// The period picker stops growing here, so a wide page doesn't stretch its four words across it.
    static let usagePeriodWidth: CGFloat = 560
    /// The iPad's page (UsageA2's layout in the content area): its chart 220 tall, the tables' fixed columns.
    static let usagePadChart: CGFloat = 220
    static let usagePadNumber: CGFloat = 72
    /// By harness on the iPad: the Mac's columns (name, a 120 gauge, tokens, cache hit, cost, then the limits).
    static let usagePadHarnessColumns: [SHTableColumns.Column] = [.flex(1), .fixed(120), .fixed(72), .fixed(72), .fixed(84), .flex(1.8)]
}

/// Usage on iPhone, iPad and iPhone Duo: every paired Mac's threads' spend. The phone stacks it in cards (UsageA2-phone); a
/// regular width draws the Mac's page (UsageA2) in the content area, reflowed to the width that area has (`UsagePageLayout`). Its
/// title and filters are the page's first rows, not the bar's items, which float over a narrow column. Read on open and every
/// minute while it shows.
struct UsageScreen: View {
    @Environment(MobileHosts.self) private var hosts
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var model = UsageDashboardModel()
    @State private var pricing: UsagePage.ModelRow?
    /// The page's width inside its gutters; 0 until it is laid out.
    @State private var width: CGFloat = 0
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1

    var body: some View {
        let regular = sizeClass == .regular
        let layout = UsagePageLayout(width: width, textScale: textScale)
        ScrollView {
            VStack(alignment: .leading, spacing: MobileLayout.usageCardGap) {
                if regular { header }
                periodPicker
                switch (model.phase, model.page) {
                case (_, let page?) where !page.isEmpty:
                    if regular {
                        UsagePadBody(page: page, layout: layout, setPrice: { pricing = $0 }, clearPrice: clear)
                    } else {
                        UsagePhoneBody(page: page, setPrice: { pricing = $0 }, clearPrice: clear)
                    }
                case (_, let page?):
                    UsageCoverageNotes(coverage: page.coverage, short: !regular)
                    SHEmptyState(Text(page.emptyTitle), message: "Threads on every Mac this page reaches show here once they spend.")
                        .frame(maxWidth: .infinity)
                case (.failed(let why), nil):
                    SHEmptyState(Text("Couldn’t read usage"), message: why).frame(maxWidth: .infinity)
                default:
                    SHBusyLabel("Reading usage…").frame(maxWidth: .infinity).padding(.vertical, SH.Space.xl)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
            .padding(.horizontal, SH.Space.xl)
            .padding(.bottom, SH.Space.xl)
        }
        // iPhone Duo held upright and iPad keep Back and the clock along the top: a solid edge, so the page doesn't read through
        // them as it scrolls. Where the bars run down the side (`DuoTopEdge`) the effect stays hidden.
        .scrollEdgeEffectStyle(regular ? .hard : .automatic, for: .top)
        .background(Color.sh.bgWindow)
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle("Usage")
        .navigationBarTitleDisplayMode(regular ? .inline : .large)
        .toolbar(removing: regular ? .title : nil)
        .toolbar {
            if !regular {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu { macChoices } label: {
                        HStack(spacing: SH.Space.xs) {
                            Text(macTitle)
                            Image(systemName: "chevron.down").imageScale(.small)
                        }
                        .foregroundStyle(Color.sh.textPrimary)
                    }
                }
            }
        }
        .task(id: usageHosts.map(\.askKey)) {
            model.hosts = usageHosts
            await model.run()
        }
        .refreshable { await model.reload() }
        .sheet(item: $pricing) { row in
            UsagePriceScreen(row: row, period: model.period) { price in try await model.setPrice(price, for: row.model) }
        }
    }

    /// The title with the filters beside it, or under it where they don't fit.
    private var header: some View {
        let title = Text("Usage").font(.sh(.title)).foregroundStyle(Color.sh.textPrimary).accessibilityAddTraits(.isHeader)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: SH.Space.m) {
                title.fixedSize()
                Spacer(minLength: SH.Space.l)
                harnessMenu
                macMenu
            }
            VStack(alignment: .leading, spacing: SH.Space.m) {
                title
                SHFlowLayout(spacing: SH.Space.m) {
                    harnessMenu
                    macMenu
                }
            }
        }
        .frame(minHeight: SH.Height.touch)
    }

    /// Short words once the long ones would be cut off in a quarter of the picker.
    private var periodPicker: some View {
        let short = UsagePageLayout(width: min(width, MobileLayout.usagePeriodWidth), textScale: textScale).shortPeriods
        let titles = short ? ["24 h", "7 d", "30 d", "90 d"]
            : [sizeClass == .regular ? "24 hours" : "24 h", "7 days", "30 days", "90 days"]
        return SHSegmentedPicker("Period", selection: Binding(get: { model.period }, set: { model.period = $0 }),
                                 options: Array(zip([UsagePeriod.day, .week, .month, .quarter], titles)), size: .touch)
            .frame(maxWidth: MobileLayout.usagePeriodWidth)
    }

    private var harnessMenu: some View {
        Menu {
            Button("All Harnesses") { model.harness = nil }
            ForEach(model.harnessChoices, id: \.self) { harness in
                Button(UsagePage.harnessTitle(harness)) { model.harness = harness }
            }
        } label: { UsageFilterLabel(title: model.harness.map(UsagePage.harnessTitle) ?? "All harnesses") }
    }

    private var macMenu: some View {
        Menu { macChoices } label: { UsageFilterLabel(title: macTitle) }
    }

    @ViewBuilder private var macChoices: some View {
        Button("All Macs") { model.host = nil }
        ForEach(model.hostChoices, id: \.id) { host in
            Button(host.name) { model.host = host.id }
        }
    }

    private var macTitle: String { model.hostChoices.first { $0.id == model.host }?.name ?? "All Macs" }

    private func clear(_ row: UsagePage.ModelRow) {
        Task { try? await model.setPrice(nil, for: row.model) }
    }

    private var usageHosts: [UsageHost] {
        hosts.hosts.map { host in
            UsageHost(id: host.id, name: host.name, client: host.connectedClient, capabilities: host.capabilities,
                      threads: host.state.agents.count,
                      revision: "\(host.phase == .connected)|\(host.modelCatalogID?.uuidString ?? "")")
        }
    }
}

/// A filter's button: what is picked and a chevron, a touch target tall.
private struct UsageFilterLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: SH.Space.s) {
            Text(title).font(.sh(.ui)).lineLimit(1)
            Image(systemName: "chevron.down").imageScale(.small).foregroundStyle(Color.sh.textTertiary)
        }
        .foregroundStyle(Color.sh.textPrimary)
        .padding(.horizontal, SH.Space.l)
        .frame(minHeight: SH.Height.touch)
        .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.s))
        .shBorder(Color.sh.lineStrong, radius: SH.Radius.s)
        .contentShape(Rectangle())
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
    var fillsHeight = false
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.s) { content }
            .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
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
            SHUsageBarChart(bars: page.bars.map(\.chart), gap: SHUsageMetrics.phoneBarGap)
                .frame(height: MobileLayout.usagePhoneChart)
                .accessibilityLabel(page.chartTitle)
            UsageLegend(items: page.legend)
        }
        ForEach(page.harnesses) { row in
            UsageHarnessCard(row: row)
        }
        if !page.models.isEmpty {
            UsageCard {
                Text("By model").font(.shSans(SHUsageMetrics.phoneCardTitle, .semibold)).foregroundStyle(sh.textPrimary)
                ForEach(Array(page.models.enumerated()), id: \.element.id) { index, row in
                    VStack(spacing: 0) {
                        if index > 0 { SHHairline() }
                        UsageRowLine {
                            Text(row.shortTitle)
                                .font(row.mono ? .shMono(SHUsageMetrics.statLabel) : .shSans(SHUsageMetrics.phoneRow))
                                .foregroundStyle(sh.textPrimary)
                        } detail: {
                            Text(row.tokens).font(.shSans(SHUsageMetrics.fine)).foregroundStyle(sh.textTertiary)
                        } value: {
                            Group {
                                if let cost = row.cost {
                                    Text(cost).foregroundStyle(sh.textPrimary)
                                } else {
                                    Button("Set price") { setPrice(row) }
                                        .foregroundStyle(sh.running)
                                        .frame(minHeight: SH.Height.touch)
                                }
                            }
                            .font(.shSans(SHUsageMetrics.phoneRow))
                            .monospacedDigit()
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
                        UsageRowLine {
                            Text(row.title).foregroundStyle(sh.textPrimary)
                        } detail: {
                            Text("\(row.threads) threads").font(.shSans(SHUsageMetrics.fine)).foregroundStyle(sh.textTertiary)
                        } value: {
                            Text(row.cost).foregroundStyle(sh.textPrimary).monospacedDigit()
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

/// The chart's harnesses, wrapping onto more lines where one doesn't hold them.
private struct UsageLegend: View {
    let items: [UsagePage.Legend]

    var body: some View {
        SHFlowLayout(spacing: SH.Space.l, lineSpacing: SH.Space.xs) {
            ForEach(items) { item in
                HStack(spacing: SH.Space.s) {
                    SHUsageDot(item.tone.color)
                    Text(item.title)
                }
            }
        }
        .font(.shSans(SHUsageMetrics.fine))
        .foregroundStyle(Color.sh.textSecondary)
    }
}

/// A row's name, its small figure and its value on one line; the name over the two figures where that line would cut it off.
private struct UsageRowLine<Name: View, Detail: View, Value: View>: View {
    /// The figures' columns on one line; stacked, they take only their own width.
    var detailWidth: CGFloat?
    var valueWidth = MobileLayout.usageCostColumn
    @ViewBuilder let name: Name
    @ViewBuilder let detail: Detail
    @ViewBuilder let value: Value

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: SH.Space.m) {
                name.lineLimit(1)
                Spacer(minLength: SH.Space.s)
                detail.lineLimit(1).fixedSize().frame(minWidth: detailWidth, alignment: .trailing)
                value.lineLimit(1).fixedSize().frame(minWidth: valueWidth, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                name.fixedSize(horizontal: false, vertical: true)
                HStack(spacing: SH.Space.m) {
                    detail
                    Spacer(minLength: SH.Space.s)
                    value
                }
            }
            .padding(.vertical, SH.Space.s)
        }
    }
}

/// A harness in a card: what it spent and its account's limits. `wide` also gives what the Mac's table has and the phone's board
/// leaves out: its share of the spend and its cache hit.
private struct UsageHarnessCard: View {
    let row: UsagePage.HarnessRow
    var wide = false
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1

    var body: some View {
        let sh = Color.sh
        UsageCard {
            UsageRowLine {
                HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                    SHUsageDot(row.tone.color)
                    Text(row.title).fontWeight(.semibold).foregroundStyle(sh.textPrimary)
                }
            } detail: {
                Text("\(row.tokens) tokens").font(.shSans(SHUsageMetrics.fine)).foregroundStyle(sh.textSecondary)
            } value: {
                Text(row.cost).foregroundStyle(sh.textPrimary).monospacedDigit()
            }
            .font(.shSans(SHUsageMetrics.phoneRow))
            if wide {
                SHMeter(fraction: row.share, height: SHUsageMetrics.gaugeHeight)
                Text("\(row.cacheHit) cache hit").font(.shSans(SHUsageMetrics.fine)).foregroundStyle(sh.textSecondary)
            }
            if let limits = row.limits {
                Text(limits.line).font(.shSans(SHUsageMetrics.fine)).foregroundStyle(sh.textSecondary)
                ForEach(limits.windows) { window in
                    HStack(spacing: SH.Space.m) {
                        Text(window.name).frame(minWidth: MobileLayout.usageLimitLabel * textScale, alignment: .leading)
                        SHUsageLimitBar(fraction: window.fraction, hot: window.hot, width: nil)
                        Text(window.percent)
                            .foregroundStyle(window.hot ? sh.lanternText : sh.textPrimary)
                            .monospacedDigit()
                            .frame(minWidth: MobileLayout.usageLimitFigure * textScale, alignment: .trailing)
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
}

// MARK: iPad

/// UsageA2 in the iPad's content area: the tiles, Cost per day, By harness, and By model beside By space.
private struct UsagePadBody: View {
    let page: UsagePage
    let layout: UsagePageLayout
    let setPrice: (UsagePage.ModelRow) -> Void
    let clearPrice: (UsagePage.ModelRow) -> Void
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1

    var body: some View {
        let sh = Color.sh
        UsageCoverageNotes(coverage: page.coverage, short: false)
        tiles
        UsageCard {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: SH.Space.l) {
                    chartTitle.fixedSize()
                    Spacer(minLength: 0)
                    UsageLegend(items: page.legend).fixedSize()
                }
                VStack(alignment: .leading, spacing: SH.Space.s) {
                    chartTitle
                    UsageLegend(items: page.legend)
                }
            }
            SHUsageBarChart(bars: page.bars.map(\.chart), ticks: page.ticks, dates: page.dates)
                .frame(height: MobileLayout.usagePadChart)
        }
        if layout.harnessTable {
            harnessTable
        } else {
            ForEach(page.harnesses) { row in
                UsageHarnessCard(row: row, wide: true)
            }
            if let footnote = page.footnote {
                Text(footnote).font(.shSans(SHUsageMetrics.fine)).foregroundStyle(sh.textSecondary)
            }
        }
        if layout.pairsTables {
            HStack(alignment: .top, spacing: SH.Space.xl) {
                models
                spaces
            }
        } else {
            models
            spaces
        }
    }

    private var chartTitle: some View {
        Text(page.chartTitle).font(.shSans(SHUsageMetrics.panelTitle, .semibold)).foregroundStyle(Color.sh.textPrimary)
    }

    /// Rows of `tileColumns`, the cards of a row as tall as its tallest.
    private var tiles: some View {
        let all = page.tiles
        let columns = layout.tileColumns
        return VStack(spacing: SH.Space.l) {
            ForEach(Array(stride(from: 0, to: all.count, by: columns)), id: \.self) { start in
                HStack(alignment: .top, spacing: SH.Space.l) {
                    ForEach(all[start..<min(start + columns, all.count)]) { tile in
                        UsageCard(fillsHeight: true) {
                            Text(tile.title).font(.shSans(SHUsageMetrics.statLabel)).foregroundStyle(Color.sh.textSecondary)
                            Text(tile.value).font(.shSans(SHUsageMetrics.statValue, .semibold)).foregroundStyle(Color.sh.textPrimary)
                                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                            Text(tile.detail ?? " ").font(.shSans(SHUsageMetrics.fine)).foregroundStyle(Color.sh.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var harnessTable: some View {
        let sh = Color.sh
        return UsageCard {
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
                        Group {
                            if let limits = row.limits {
                                // One line, or the account over its windows where the column is narrower.
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: SH.Space.s) {
                                        Text(limits.account)
                                        ForEach(limits.windows) { limit($0) }
                                    }
                                    VStack(alignment: .leading, spacing: SH.Space.xxs) {
                                        Text(limits.account)
                                        ForEach(limits.windows) { window in
                                            HStack(spacing: SH.Space.s) { limit(window) }
                                        }
                                    }
                                    .padding(.vertical, SH.Space.xs)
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
    }

    @ViewBuilder private func limit(_ window: UsageLimits.Window) -> some View {
        Text(window.short)
        SHUsageLimitBar(fraction: window.fraction, hot: window.hot)
        Text(window.percent).foregroundStyle(window.hot ? Color.sh.lanternText : Color.sh.textSecondary)
    }

    private var models: some View {
        let sh = Color.sh
        return UsageCard {
            Text("By model").font(.shSans(SHUsageMetrics.panelTitle, .semibold)).foregroundStyle(sh.textPrimary)
            ForEach(page.models) { row in
                VStack(spacing: 0) {
                    SHHairline()
                    UsageRowLine(detailWidth: MobileLayout.usagePadNumber * textScale, valueWidth: MobileLayout.usagePadNumber * textScale) {
                        Text(row.title)
                            .font(row.mono ? .shMono(SHUsageMetrics.statLabel) : .shSans(SHUsageMetrics.row))
                            .foregroundStyle(sh.textPrimary)
                            .truncationMode(.middle)
                    } detail: {
                        Text(row.tokens).foregroundStyle(sh.textSecondary)
                    } value: {
                        Group {
                            if let cost = row.cost {
                                Text(cost).foregroundStyle(sh.textPrimary)
                            } else {
                                Button("Set price") { setPrice(row) }
                                    .foregroundStyle(sh.running)
                                    .frame(minHeight: SH.Height.touch)
                            }
                        }
                    }
                    .font(.shSans(SHUsageMetrics.row))
                    .monospacedDigit()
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
    }

    private var spaces: some View {
        let sh = Color.sh
        return UsageCard {
            Text("By space").font(.shSans(SHUsageMetrics.panelTitle, .semibold)).foregroundStyle(sh.textPrimary)
            ForEach(page.spaces) { row in
                VStack(spacing: 0) {
                    SHHairline()
                    UsageRowLine {
                        Text(row.title).foregroundStyle(sh.textPrimary)
                    } detail: {
                        Text(row.threads).foregroundStyle(sh.textSecondary)
                    } value: {
                        Text(row.cost).foregroundStyle(sh.textPrimary)
                        }
                    .font(.shSans(SHUsageMetrics.row))
                    .monospacedDigit()
                    .frame(minHeight: MobileLayout.usageRowHeight + SH.Space.xs)
                    .accessibilityElement(children: .combine)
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
