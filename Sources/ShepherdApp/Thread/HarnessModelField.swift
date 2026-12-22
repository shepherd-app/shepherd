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
    var explicitHarness = false
    var minWidth: CGFloat = 0
    var piOnly = false
    var onChoose: ((String) -> Void)?

    @Environment(\.modelPickerContext) private var context
    @State private var picker = HarnessPickerState()
    @State private var presented = false
    @State private var names: [String: String]?

    private var owner: UUID? { hostID == PageHost.localID ? nil : hostID }

    private var catalogID: String { selection.hasPrefix("pi:") ? String(selection.dropFirst(3)) : selection }

    private var label: String {
        guard !selection.isEmpty else { return resetTitle }
        let (engine, bare) = AgentEngine.parse(selection)
        let name = names?[catalogID] ?? bare
        return piOnly ? name : HarnessModelPicker.name(of: engine) + " · " + name
    }

    var body: some View {
        Button {
            picker.open(nil, recent: RecentModels.load().map(\.id), current: catalogID)
            presented = true
        } label: {
            SHPopupLabel(label, mono: !selection.isEmpty).frame(minWidth: minWidth)
        }
        .buttonStyle(.plain)
        .shFocusRing(radius: SH.Radius.xs, color: .sh.running)
        .accessibilityLabel(title).accessibilityValue(label)
        .task(id: owner) {
            names = nil
            guard AgentEngine.parse(selection).engine == .claude else { return }
            let listing = await loadListing()
            if !Task.isCancelled { names = listing?.names }
        }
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
            }, close: { presented = false })
            .frame(width: SHHarnessPickerMetrics.width)
            .task(id: owner) {
                let listing = await loadListing()
                guard !Task.isCancelled else { return }
                names = listing?.names
                let models = Self.catalog(listing ?? ModelListing(models: [], defaultModel: nil),
                                          imagesOnly: imagesOnly, piOnly: piOnly,
                                          enabled: owner == nil ? context?.harnesses : nil)
                picker.update(models, current: catalogID)
            }
        }
    }

    private func loadListing() async -> ModelListing? {
        if let owner { return await context?.remoteListing(owner) }
        return await context?.listing()
    }

    static func catalog(_ listing: ModelListing, imagesOnly: Bool, piOnly: Bool,
                        enabled: [HarnessModelPicker.Harness]? = nil) -> HarnessModelPicker {
        var choices = piOnly ? listing : listing.forNewThreads
        if imagesOnly { choices.models = choices.imageCapableModels }
        let on = piOnly ? [.init(.pi)] : enabled ?? listing.pickerHarnesses
        if let on { choices.models.removeAll { id in !on.contains { $0.id == AgentEngine.parse(id).engine } } }
        return HarnessModelPicker(listing: choices, on: on)
    }
}
