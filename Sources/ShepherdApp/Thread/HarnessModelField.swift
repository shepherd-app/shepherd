import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar
import ShepherdUI

/// A model-only choice. An empty value keeps the caller's default or inheritance rule.
struct HarnessModelField: View {
    let title: String
    @Binding var selection: String
    let resetTitle: String
    var hostID: UUID?
    var imagesOnly = false
    /// A small job's model: only harnesses that can do it are offered. The label still names a saved model of another.
    var job: HarnessJob?
    var explicitHarness = false
    /// A subagent's model: helpers can't run on Antigravity.
    var forHelpers = false
    var minWidth: CGFloat = 0
    var piOnly = false
    var onChoose: ((String) -> Void)?

    @Environment(\.modelPickerContext) private var context
    @State private var picker = HarnessPickerState()
    @State private var presented = false

    private var owner: UUID? { hostID == PageHost.localID ? nil : hostID }

    private var catalogID: String { selection.hasPrefix("pi:") ? String(selection.dropFirst(3)) : selection }

    private var label: String {
        guard !selection.isEmpty else { return resetTitle }
        let (engine, bare) = AgentEngine.parse(selection)
        // The listing loads only with the popover: the names the app's listings gave name the label before it opens.
        let model = ModelNames.shared.name(of: selection) ?? bare
        return piOnly ? model : HarnessModelPicker.name(of: engine) + " · " + model
    }

    var body: some View {
        Button {
            picker.open(context?.known(owner).map(catalog), recent: RecentModels.load().map(\.id), current: catalogID)
            presented = true
        } label: {
            SHPopupLabel(label, mono: !selection.isEmpty).frame(minWidth: minWidth)
        }
        .buttonStyle(.plain)
        .shFocusRing(radius: SH.Radius.xs, color: .sh.running)
        .accessibilityLabel(title).accessibilityValue(label)
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            HarnessPicker(state: picker, thinking: [], currentThinking: nil, speeds: [], currentSpeed: "",
                          resetTitle: resetTitle, choose: { choice in
                presented = false
                let value = explicitHarness && !choice.isEmpty && AgentEngine.parse(choice).engine == .pi ? "pi:" + choice : choice
                selection = value
                onChoose?(value)
                if !choice.isEmpty { RecentModels.record(choice, thread: nil) }
            }, chooseThinking: { _ in }, chooseSpeed: { _ in }, openSettings: { engine in
                presented = false
                context?.openSettings(engine, owner)
            }, close: { presented = false }, retry: {
                await context?.retryFailed(owner)
                await loadModels()
            })
            .frame(width: SHHarnessPickerMetrics.width)
            .task(id: owner) { await loadModels() }
            // The first answer can be the host's last one, with the harnesses' new one behind it.
            .onChange(of: context?.known(owner)) { _, known in
                if let known { picker.update(catalog(known), current: catalogID) }
            }
        }
    }

    private func loadModels() async {
        let listing: ModelListing?
        if let owner { listing = await context?.remoteListing(owner) }
        else { listing = await context?.listing() }
        guard !Task.isCancelled else { return }
        picker.update(catalog(listing ?? context?.known(owner) ?? ModelListing(models: [], defaultModel: nil)), current: catalogID)
    }

    private func catalog(_ listing: ModelListing) -> HarnessModelPicker {
        Self.catalog(listing, imagesOnly: imagesOnly, piOnly: piOnly, job: job, offersAntigravity: !forHelpers,
                     enabled: owner == nil ? context?.harnesses : nil)
    }

    static func catalog(_ listing: ModelListing, imagesOnly: Bool, piOnly: Bool, job: HarnessJob? = nil, offersAntigravity: Bool = true,
                        enabled: [HarnessModelPicker.Harness]? = nil) -> HarnessModelPicker {
        let listing = job.map(listing.offering) ?? listing
        var choices = piOnly ? listing : listing.forNewThreads
        if imagesOnly { choices.models = choices.imageCapableModels }
        let offered = enabled?.filter { harness in job.map { HarnessSupport.does($0, harness: harness.id.rawValue) } ?? true }
        let on = piOnly ? [.init(.pi)] : offered ?? listing.pickerHarnesses
        if let on { choices.models.removeAll { id in !on.contains { $0.id == AgentEngine.parse(id).engine } } }
        let picker = HarnessModelPicker(listing: choices, on: on)
        return offersAntigravity ? picker : picker.withoutHarness(.antigravity)
    }
}
