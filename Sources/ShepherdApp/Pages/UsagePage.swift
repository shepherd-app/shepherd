import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// The Usage page in the main column (UsageA2): what every Mac's threads spent, read on open and every minute while it shows.
struct UsageDestination: View {
    var vm: ShepherdViewModel
    var chrome = PageHeaderChrome()
    @State private var model = UsageDashboardModel()
    @State private var pricing: UsagePage.ModelRow?

    var body: some View {
        let _ = SHRenderProbe.tick("page.usage")
        UsagePageView(state: UsagePageState(model), chrome: chrome, actions: actions)
            // Asked again whenever a Mac connects, leaves or changes what it serves.
            .task(id: hostsKey) {
                model.hosts = hosts
                await model.run()
            }
            .sheet(item: $pricing) { row in
                UsagePriceSheet(row: row, period: model.period) { price in
                    try await model.setPrice(price, for: row.model)
                }
                .dialogSheetFrame()
            }
    }

    private var actions: UsagePageActions {
        UsagePageActions(
            period: { model.period = $0 }, harness: { model.harness = $0 }, host: { model.host = $0 },
            setPrice: { pricing = $0 },
            clearPrice: { row in Task { try? await model.setPrice(nil, for: row.model) } })
    }

    /// This Mac's host and every paired Mac, as the page asks them.
    private var hosts: [UsageHost] {
        var list: [UsageHost] = []
        if let local = vm.localHost {
            list.append(UsageHost(id: local.id, name: "This Mac", client: local.usageClient, capabilities: local.capabilities,
                                  threads: local.state.agents.count))
        }
        for connection in vm.remoteHosts.connections {
            list.append(UsageHost(id: connection.id, name: connection.config.name, client: connection.usageClient,
                                  capabilities: connection.capabilities, threads: connection.state.agents.count))
        }
        return list
    }

    private var hostsKey: [String] {
        ([vm.localHost].compactMap { $0 } + vm.remoteHosts.connections).map { connection in
            "\(connection.id)|\(connection.phase == .connected)|\(connection.capabilityRevision)|\(connection.config.name)"
        }
    }
}

/// What the page's controls do.
struct UsagePageActions {
    var period: (UsagePeriod) -> Void = { _ in }
    var harness: (String?) -> Void = { _ in }
    var host: (UUID?) -> Void = { _ in }
    var setPrice: (UsagePage.ModelRow) -> Void = { _ in }
    var clearPrice: (UsagePage.ModelRow) -> Void = { _ in }
}

/// The page's values, read once from its model.
struct UsagePageState: Equatable {
    var page: UsagePage?
    var phase: UsageDashboardModel.Phase
    var period: UsagePeriod
    var harness: String?
    var harnesses: [String]
    var host: UUID?
    var hosts: [UsageHostChoice]

    @MainActor init(_ model: UsageDashboardModel) {
        page = model.page
        phase = model.phase
        period = model.period
        harness = model.harness
        harnesses = model.harnessChoices
        host = model.host
        hosts = model.hostChoices.map { UsageHostChoice(id: $0.id, name: $0.name) }
    }

    init(page: UsagePage?, phase: UsageDashboardModel.Phase, period: UsagePeriod = .month, harness: String? = nil, harnesses: [String] = [],
         host: UUID? = nil, hosts: [UsageHostChoice] = []) {
        self.page = page
        self.phase = phase
        self.period = period
        self.harness = harness
        self.harnesses = harnesses
        self.host = host
        self.hosts = hosts
    }
}

struct UsageHostChoice: Equatable, Identifiable {
    var id: UUID
    var name: String
}

@MainActor
extension UsageTone {
    /// The harness's color on the page: Pi in the primary text color, Kestrel in running blue, the rest tertiary.
    var color: Color {
        switch self {
        case .primary: Color.sh.textPrimary
        case .running: Color.sh.running
        case .tertiary: Color.sh.textTertiary
        }
    }
}

/// The page: its bar (the period, then All harnesses and All Macs), then the coverage line, the tiles, Cost per day, By harness,
/// and By model beside By space.
struct UsagePageView: View {
    let state: UsagePageState
    var chrome = PageHeaderChrome()
    var actions = UsagePageActions()

    var body: some View {
        VStack(spacing: 0) {
            SHPageHeader("Usage", leadingInset: chrome.leadingInset, sidebar: chrome.showSidebar,
                         sidebarShortcut: KeybindingsStore.shared.display(.toggleSidebar), rule: false) {
                SHSegmentedPicker("Period", selection: Binding(get: { state.period }, set: actions.period),
                                  options: [(.day, "24 hours"), (.week, "7 days"), (.month, "30 days"), (.quarter, "90 days")])
                    .fixedSize()
            } trailing: {
                SHPopupMenu(state.harness.map(UsagePage.harnessTitle) ?? "All harnesses", minWidth: 0) {
                    Button("All Harnesses") { actions.harness(nil) }
                    ForEach(state.harnesses, id: \.self) { harness in
                        Button(UsagePage.harnessTitle(harness)) { actions.harness(harness) }
                    }
                }
                SHPopupMenu(state.hosts.first { $0.id == state.host }?.name ?? "All Macs", minWidth: 0) {
                    Button("All Macs") { actions.host(nil) }
                    ForEach(state.hosts) { host in
                        Button(host.name) { actions.host(host.id) }
                    }
                }
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding([.top, .trailing, .bottom], AppLayout.toolbarTop)
        .background(Color.sh.bgWindow)
    }

    @ViewBuilder private var content: some View {
        switch (state.phase, state.page) {
        case (_, let page?) where !page.isEmpty:
            ScrollView {
                UsageBody(page: page, actions: actions)
                    .padding(EdgeInsets(top: AppLayout.usageTop, leading: AppLayout.usageLeading,
                                        bottom: AppLayout.usageBottom, trailing: AppLayout.usageTrailing))
            }
        case (_, let page?):
            VStack(spacing: SH.Space.l) {
                UsageCoverageLines(coverage: page.coverage)
                SHEmptyState(Text(page.emptyTitle), message: "Threads on every Mac this page reaches show here once they spend.")
            }
            .padding(AppLayout.usageLeading)
            .frame(maxHeight: .infinity)
        case (.failed(let why), nil):
            SHEmptyState(Text("Couldn’t read usage"), message: why)
                .frame(maxHeight: .infinity)
        default:
            SHBusyLabel("Reading usage…")
                .frame(maxHeight: .infinity)
        }
    }
}

/// The coverage line: a Mac that didn't answer, and the threads that aren't counted.
struct UsageCoverageLines: View {
    let coverage: [UsageCoverage]

    var body: some View {
        if !coverage.isEmpty {
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                ForEach(coverage, id: \.self) { line in
                    HStack(spacing: SH.Space.s) {
                        SHUsageDot(Color.sh.lantern)
                        Text(line.sentence)
                    }
                }
            }
            .font(.shSans(SHUsageMetrics.fine))
            .foregroundStyle(Color.sh.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct UsageBody: View {
    let page: UsagePage
    let actions: UsagePageActions

    var body: some View {
        VStack(alignment: .leading, spacing: AppLayout.usageGap) {
            UsageCoverageLines(coverage: page.coverage)
            HStack(alignment: .top, spacing: AppLayout.usageGap) {
                ForEach(page.tiles) { tile in UsageTile(tile: tile) }
            }
            UsagePanel(page.chartTitle) {
                ForEach(page.legend) { item in
                    HStack(spacing: 0) {
                        SHUsageDot(item.tone.color).padding(.trailing, SH.Space.s)
                        Text(item.title)
                    }
                    .font(.shSans(SHUsageMetrics.fine))
                    .foregroundStyle(Color.sh.textSecondary)
                }
            } content: {
                SHUsageBarChart(bars: page.bars.map(\.chart), ticks: page.ticks, dates: page.dates)
                    .frame(height: AppLayout.usageChartHeight)
                    .accessibilityLabel(page.chartTitle)
            }
            UsagePanel("By harness") {
                UsageHarnessTable(rows: page.harnesses, footnote: page.footnote)
            }
            HStack(alignment: .top, spacing: AppLayout.usageGap) {
                UsagePanel("By model") {
                    UsageModelTable(rows: page.models, actions: actions)
                }
                .containerRelativeFrame(.horizontal) { width, _ in
                    (width - AppLayout.usageGap) * AppLayout.usageModelShare / (AppLayout.usageModelShare + 1)
                }
                UsagePanel("By space") {
                    UsageSpaceTable(rows: page.spaces)
                }
            }
        }
    }
}

@MainActor
extension UsagePage.Bar {
    var chart: SHUsageBarChart.Bar {
        .init(id: id, segments: segments.map { .init(color: $0.tone.color, fraction: $0.fraction) }, spoken: spoken)
    }
}

/// A stat tile: its label, its figure and a small line.
private struct UsageTile: View {
    let tile: UsagePage.Tile

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(tile.title)
                .font(.shSans(SHUsageMetrics.statLabel))
                .foregroundStyle(Color.sh.textSecondary)
            Text(tile.value)
                .font(.shSans(SHUsageMetrics.statValue, .semibold))
                .foregroundStyle(Color.sh.textPrimary)
                .monospacedDigit()
                .padding(.top, SH.Space.xs)
            Text(tile.detail ?? " ")
                .font(.shSans(SHUsageMetrics.fine))
                .foregroundStyle(Color.sh.textTertiary)
                .lineLimit(1)
                .padding(.top, SH.Space.xxs)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, AppLayout.usagePanelVertical)
        .padding(.horizontal, AppLayout.usagePanelHorizontal)
        .shCard(lift: true)
        .accessibilityElement(children: .combine)
    }
}

/// A panel: its title (and what sits beside it), then its content, on a lifted card.
private struct UsagePanel<Trailing: View, Content: View>: View {
    let title: String
    let trailing: Trailing
    let content: Content

    init(_ title: String, @ViewBuilder trailing: () -> Trailing, @ViewBuilder content: () -> Content) {
        self.title = title
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppLayout.usagePanelHeadGap) {
            HStack(spacing: AppLayout.usageLegendGap) {
                Text(title)
                    .font(.shSans(SHUsageMetrics.panelTitle, .semibold))
                    .foregroundStyle(Color.sh.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                trailing
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, AppLayout.usagePanelVertical)
        .padding(.horizontal, AppLayout.usagePanelHorizontal)
        .shCard(lift: true)
    }
}

extension UsagePanel where Trailing == EmptyView {
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.init(title, trailing: { EmptyView() }, content: content)
    }
}

/// By harness: name, share, tokens, cache hit, cost and the subscription's limits; then what ≈ means.
private struct UsageHarnessTable: View {
    let rows: [UsagePage.HarnessRow]
    let footnote: String?

    var body: some View {
        let sh = Color.sh
        let columns = AppLayout.usageHarnessColumns
        VStack(alignment: .leading, spacing: 0) {
            SHTableColumns(columns, spacing: 0) {
                head("Harness")
                head("Share")
                head("Tokens", trailing: true)
                head("Cache hit", trailing: true)
                head("Cost", trailing: true)
                head("Subscription limits").padding(.leading, AppLayout.usageLimitsIndent)
            }
            .padding(.bottom, AppLayout.usageHarnessRowVertical)
            .overlay(alignment: .bottom) { SHHairline() }
            ForEach(rows) { row in
                SHTableColumns(columns, spacing: 0) {
                    HStack(spacing: SH.Space.s) {
                        SHUsageDot(row.tone.color)
                        Text(row.title).foregroundStyle(sh.textPrimary)
                    }
                    .padding(.trailing, SH.Space.l)
                    SHMeter(fraction: row.share, height: SHUsageMetrics.gaugeHeight)
                        .frame(width: AppLayout.usageShareGauge)
                    cell(row.tokens, secondary: true)
                    cell(row.cacheHit, secondary: true)
                    cell(row.cost, secondary: false)
                    UsageLimitsCell(limits: row.limits)
                        .padding(.leading, AppLayout.usageLimitsIndent)
                }
                .font(.shSans(SHUsageMetrics.row))
                .padding(.vertical, AppLayout.usageHarnessRowVertical)
                .overlay(alignment: .bottom) { SHHairline() }
                .accessibilityElement(children: .combine)
            }
            if let footnote {
                Text(footnote)
                    .font(.shSans(SHUsageMetrics.fine))
                    .foregroundStyle(sh.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, AppLayout.usagePanelHeadGap)
            }
        }
    }

    private func head(_ text: String, trailing: Bool = false) -> some View {
        Text(text)
            .font(.shSans(SHUsageMetrics.fine))
            .foregroundStyle(Color.sh.textSecondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: trailing ? .trailing : .leading)
            .padding(.trailing, SH.Space.l)
    }

    private func cell(_ text: String, secondary: Bool) -> some View {
        Text(text)
            .foregroundStyle(secondary ? Color.sh.textSecondary : Color.sh.textPrimary)
            .monospacedDigit()
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.trailing, SH.Space.l)
    }
}

/// A harness's account and its 5h and Week windows; amber over 80%.
private struct UsageLimitsCell: View {
    let limits: UsageLimits?

    var body: some View {
        HStack(spacing: SH.Space.l) {
            if let limits {
                Text(limits.account).lineLimit(1)
                ForEach(limits.windows) { window in
                    HStack(spacing: SH.Space.s) {
                        Text(window.short)
                        SHUsageLimitBar(fraction: window.fraction, hot: window.hot)
                        Text(window.percent)
                            .monospacedDigit()
                            .foregroundStyle(window.hot ? Color.sh.lanternText : Color.sh.textSecondary)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(window.name), \(window.percent) used")
                }
            } else {
                Text("—")
            }
        }
        .font(.shSans(SHUsageMetrics.fine))
        .foregroundStyle(Color.sh.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// By model: a model with no price offers Set price; one with a price the person set can be changed or cleared.
private struct UsageModelTable: View {
    let rows: [UsagePage.ModelRow]
    let actions: UsagePageActions

    var body: some View {
        let sh = Color.sh
        let columns = AppLayout.usageModelColumns
        VStack(spacing: 0) {
            SHTableColumns(columns, spacing: AppLayout.usageTableGap) {
                head("Model")
                head("Share")
                head("Tokens", trailing: true)
                head("Cache hit", trailing: true)
                head("Cost", trailing: true)
            }
            .frame(height: AppLayout.usageHeadHeight)
            .padding(.horizontal, AppLayout.usageRowInset)
            ForEach(rows) { row in
                SHTableColumns(columns, spacing: AppLayout.usageTableGap) {
                    Text(row.title)
                        .font(row.mono ? .shMono(SHUsageMetrics.statLabel) : .shSans(SHUsageMetrics.row))
                        .foregroundStyle(sh.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    SHMeter(fraction: row.share, height: SHUsageMetrics.gaugeHeight)
                    number(row.tokens)
                    number(row.cacheHit)
                    if let cost = row.cost {
                        Text(cost).monospacedDigit().foregroundStyle(sh.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    } else {
                        Button("Set price") { actions.setPrice(row) }
                            .buttonStyle(.shLink)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .font(.shSans(SHUsageMetrics.row))
                .lineLimit(1)
                .frame(height: AppLayout.usageRowHeight)
                .padding(.horizontal, AppLayout.usageRowInset)
                .overlay(alignment: .top) { SHHairline() }
                .contentShape(Rectangle())
                .contextMenu {
                    if row.model != UsageDashboard.summariesModel {
                        Button("Set Price…") { actions.setPrice(row) }
                        if row.price != nil { Button("Clear Price") { actions.clearPrice(row) } }
                    }
                }
            }
        }
    }

    private func head(_ text: String, trailing: Bool = false) -> some View {
        Text(text)
            .font(.shSans(SHUsageMetrics.fine))
            .foregroundStyle(Color.sh.textTertiary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: trailing ? .trailing : .leading)
    }

    private func number(_ text: String) -> some View {
        Text(text).monospacedDigit().foregroundStyle(Color.sh.textSecondary).frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct UsageSpaceTable: View {
    let rows: [UsagePage.SpaceRow]

    var body: some View {
        let sh = Color.sh
        let columns = AppLayout.usageSpaceColumns
        VStack(spacing: 0) {
            SHTableColumns(columns, spacing: AppLayout.usageTableGap) {
                Text("Space").frame(maxWidth: .infinity, alignment: .leading)
                Text("Threads").frame(maxWidth: .infinity, alignment: .trailing)
                Text("Cost").frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.shSans(SHUsageMetrics.fine))
            .foregroundStyle(sh.textTertiary)
            .lineLimit(1)
            .frame(height: AppLayout.usageHeadHeight)
            .padding(.horizontal, AppLayout.usageRowInset)
            ForEach(rows) { row in
                SHTableColumns(columns, spacing: AppLayout.usageTableGap) {
                    Text(row.title).foregroundStyle(sh.textPrimary).frame(maxWidth: .infinity, alignment: .leading)
                    Text(row.threads).foregroundStyle(sh.textSecondary).frame(maxWidth: .infinity, alignment: .trailing)
                    Text(row.cost).foregroundStyle(sh.textPrimary).frame(maxWidth: .infinity, alignment: .trailing)
                }
                .font(.shSans(SHUsageMetrics.row))
                .monospacedDigit()
                .lineLimit(1)
                .frame(height: AppLayout.usageRowHeight)
                .padding(.horizontal, AppLayout.usageRowInset)
                .overlay(alignment: .top) { SHHairline() }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// Price for a model (UsageA2-price): input, output and the cache prices (the input price when left empty), per million tokens;
/// what the period's tokens would cost at it; Cancel and Save price.
struct UsagePriceSheet: View {
    let row: UsagePage.ModelRow
    let period: UsagePeriod
    let save: (UsagePrice?) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var output = ""
    @State private var cacheRead = ""
    @State private var cacheWrite = ""
    @State private var saving = false
    @State private var problem: String?

    var body: some View {
        let sh = Color.sh
        let inset = SHDialogMetrics.inset
        VStack(alignment: .leading, spacing: SH.Space.xl) {
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                (Text("Price for ") + Text(row.model).font(.shMono(SHUsageMetrics.row)).fontWeight(.regular))
                    .shText(.title)
                    .foregroundStyle(sh.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(UsagePriceForm.explanation(hasPrice: row.cost != nil))
                    .font(.shSans(SHUsageMetrics.fine))
                    .foregroundStyle(sh.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Grid(horizontalSpacing: SH.Space.l, verticalSpacing: SH.Space.l) {
                GridRow {
                    field("Input", text: $input, placeholder: "0.00")
                    field("Output", text: $output, placeholder: "0.00")
                }
                GridRow {
                    field("Cache read", text: $cacheRead, placeholder: "Same as input")
                    field("Cache write", text: $cacheWrite, placeholder: "Same as input")
                }
            }
            Text(problem ?? UsagePriceForm.preview(row.amount, price: form.price, period: period))
                .font(.shSans(SHUsageMetrics.fine))
                .foregroundStyle(problem == nil ? sh.textSecondary : sh.failed)
            HStack(spacing: SH.Space.m) {
                Spacer(minLength: 0)
                Button("Cancel") { dismiss() }
                    .buttonStyle(.sh(.secondary))
                    .keyboardShortcut(.cancelAction)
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
                .buttonStyle(.sh(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(form.price == nil || saving)
            }
        }
        .padding(inset)
        .frame(width: AppLayout.usagePriceWidth)
        .background(sh.bgWindow)
        .onAppear {
            let start = UsagePriceForm(row.price)
            input = start.input
            output = start.output
            cacheRead = start.cacheRead
            cacheWrite = start.cacheWrite
        }
    }

    private var form: UsagePriceForm {
        UsagePriceForm(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: SH.Space.xs) {
            Text(label)
                .font(.shSans(SHUsageMetrics.fine))
                .foregroundStyle(Color.sh.textSecondary)
            HStack(spacing: SH.Space.xs) {
                Text("$").foregroundStyle(Color.sh.textPrimary)
                TextField(label, text: text, prompt: Text(placeholder).foregroundStyle(Color.sh.textTertiary))
                    .labelsHidden()
                    .accessibilityLabel("\(label), dollars per million tokens")
                Text("per 1M").foregroundStyle(Color.sh.textTertiary)
            }
            .font(.shSans(SHUsageMetrics.row))
            .shField()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
