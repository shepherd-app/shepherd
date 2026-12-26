import SwiftUI

/// A fixed slot: the name may truncate, but the running harness never does.
public struct SHComposerHarnessMark: View {
  let id: String
  public init(id: String) { self.id = id }

  public var body: some View {
    SHHarnessLogo(id: id)
      .frame(width: SH.Space.xl, height: SH.Space.xl)
      .accessibilityHidden(true)
  }
}

/// The single model · thinking button on SHComposer: the model's name in mono, a dot, the
/// thinking level, and a bolt only while speed is Fast (`SHFastBolt`). Standard draws nothing, a
/// model without thinking has no level, and a model without speed has no bolt.
public struct SHModelSettingsLabel: View {
  let model: String
  let thinking: String?
  let fast: Bool
  let changeable: Bool
  /// The harness, quiet before the model, where more than one is on (HarnessPicker boards: "Kestrel gpt-6 Medium").
  let harness: String?

  let harnessID: String?
  /// The model can't run now (HarnessReadyMac): a warning leads the chip.
  let warning: Bool

  public init(model: String, thinking: String? = nil, fast: Bool = false, changeable: Bool = true, harness: String? = nil,
              harnessID: String? = nil, warning: Bool = false) {
    self.warning = warning
    self.harnessID = harnessID
    self.harness = harness
    self.model = model
    self.thinking = thinking
    self.fast = fast
    self.changeable = changeable
  }

  public var body: some View {
    // The boards' `.mdl`: the model in `ui`, its level dimmed after it ("claude-opus Medium").
    HStack(spacing: SH.Space.xs + 1) {
      if warning { SHChipWarning() }
      if let harnessID {
        SHComposerHarnessMark(id: harnessID)
      } else if let harness {
        Text(harness).font(.sh(.ui)).foregroundStyle(Color.sh.textTertiary).fixedSize()
      }
      Text(model.isEmpty ? "Default" : model).font(.sh(.ui)).lineLimit(1).truncationMode(.middle)
      if let thinking {
        Text(thinking).font(.sh(.ui)).foregroundStyle(Color.sh.textTertiary).fixedSize()
      }
      if fast { SHFastBolt() }
      if changeable { SHChipChevron() }
    }
  }
}

/// The attention triangle that leads a model chip whose model can't run.
struct SHChipWarning: View {
  var body: some View {
    Image(systemName: "exclamationmark.triangle").font(.sh(.ui, weight: .medium)).foregroundStyle(AgentState.attention.color)
      .accessibilityLabel("Can’t run")
  }
}

/// The quiet worktree chip in the composer's trailing controls: the glyph, the branch in mono,
/// a lantern ●n for changed files, and the chevron, all in the chip's `textSecondary`.
public struct SHComposerBranchLabel: View {
  let branch: String
  let changes: Int
  let checkout: Bool
  let host: String?

  public init(branch: String, changes: Int, checkout: Bool = false, host: String? = nil) {
    self.branch = branch
    self.changes = changes
    self.checkout = checkout
    self.host = host
  }

  public var body: some View {
    HStack(spacing: SH.Space.s) {
      Image(systemName: checkout ? "house" : "square.on.square")
        .font(.shSans(SHComposerMetrics.branchSymbol, .medium))
      Text(branch).font(.shMono(SHComposerMetrics.branchText))
        .lineLimit(1).truncationMode(.middle).layoutPriority(-1)
      if changes > 0 {
        Text("●\(changes)").font(.shMono(SHComposerMetrics.branchCount)).foregroundStyle(
          Color.sh.lanternText
        )
        .fixedSize().shContentTransition(.numeric())
      }
      if let host {
        Text(host).font(.shMono(SHComposerMetrics.branchCount)).foregroundStyle(
          Color.sh.textTertiary)
      }
      SHChipChevron()
    }
  }
}
