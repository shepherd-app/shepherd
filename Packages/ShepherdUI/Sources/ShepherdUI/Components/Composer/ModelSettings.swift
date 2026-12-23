import SwiftUI

/// A fixed slot: the name may truncate, but the running harness never does.
public struct SHComposerHarnessMark: View {
  let id: String
  public init(id: String) { self.id = id }

  public var body: some View {
    Group {
      if id == "pi" {
        Text(verbatim: "π").font(.sh(.ui, weight: .medium))
      } else {
        SHHarnessLogo(id: id)
      }
    }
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

  public init(model: String, thinking: String? = nil, fast: Bool = false, changeable: Bool = true, harness: String? = nil,
              harnessID: String? = nil) {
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

/// Where ↑↓ stop in the popover, top to bottom: each model, All models…, each thinking level,
/// each speed. ↩ chooses the stop, and the pointer moves it too.
struct SHModelSettingsStops: Equatable {
  enum Stop: Equatable {
    case model(Int)
    case allModels
    case thinking(Int)
    case speed(Int)
  }

  var models: Int
  var thinking: Int
  var speeds: Int

  var count: Int { models + 1 + thinking + speeds }

  func stop(at index: Int) -> Stop? {
    guard (0..<count).contains(index) else { return nil }
    if index < models { return .model(index) }
    if index == models { return .allModels }
    let past = index - models - 1
    return past < thinking ? .thinking(past) : .speed(past - thinking)
  }

  func index(of stop: Stop) -> Int {
    switch stop {
    case .model(let index): index
    case .allModels: models
    case .thinking(let index): models + 1 + index
    case .speed(let index): models + 1 + thinking + index
    }
  }

  /// `index` moved by `step`, held inside the list.
  func moved(_ index: Int, by step: Int) -> Int {
    min(max(0, index + step), max(0, count - 1))
  }
}

/// What a search in the popover finds: every word typed appears somewhere in the model's id,
/// ignoring case. Ids join their words with hyphens ("muse-wonder-full-1.0") where people type
/// spaces ("muse won"), so the words match one by one instead of the search as one literal
/// string. A blank search matches everything (the popover shows its quick choices instead).
enum SHModelSearch {
  static func results(query: String, in models: [SHModelOption], current: String?) -> [SHModelOption] {
    let words = query.lowercased().split(separator: " ").map(String.init)
    return models.compactMap { model in
      let key = model.id.lowercased()
      guard words.allSatisfy({ key.contains($0) }) else { return nil }
      var result = model
      result.isCurrent = model.id == current
      return result
    }
  }
}

/// SHComposer's one popover (SHModelSettings): the model, the thinking level and the speed. The
/// button that opens it reads model · thinking, plus a bolt when speed is Fast.
///
/// MODEL lists the current model and one recent (a bolt marks a model with a Fast tier, a check
/// the current one) over All models…, with search across the full catalog. THINKING is a segmented
/// control of the levels the model takes, and SPEED a segmented control of its tiers (Standard | Fast). Only what the model really
/// offers appears: no Speed row for a model without a raised tier. A model choice closes the
/// popover; a level or a speed can change while it stays open. ↑↓ move, ↩ chooses, esc closes.
public struct SHModelSettings: View {
  let models: [SHModelOption]
  let searchModels: [SHModelOption]
  let thinking: [SHThinkingOption]
  let currentThinking: String?
  let speeds: [SHSpeedOption]
  let currentSpeed: String
  let modelEnabled: Bool
  let thinkingEnabled: Bool
  let speedEnabled: Bool
  let maxHeight: CGFloat?
  let chooseModel: (SHModelOption) -> Void
  let chooseThinking: (String) -> Void
  let chooseSpeed: (String) -> Void
  let allModels: () -> Void
  let close: () -> Void
  @State private var selection = 0
  @State private var scrub = SHMeterScrub()
  @State private var query = ""
  @State private var matches: [SHModelOption] = []
  @FocusState private var focused: Bool

  public init(
    models: [SHModelOption], searchModels: [SHModelOption] = [], thinking: [SHThinkingOption], currentThinking: String?,
    speeds: [SHSpeedOption], currentSpeed: String, modelEnabled: Bool = true,
    thinkingEnabled: Bool = true, speedEnabled: Bool = true, maxHeight: CGFloat? = nil,
    chooseModel: @escaping (SHModelOption) -> Void, chooseThinking: @escaping (String) -> Void,
    chooseSpeed: @escaping (String) -> Void, allModels: @escaping () -> Void,
    close: @escaping () -> Void
  ) {
    self.models = models
    self.searchModels = searchModels
    self.thinking = thinking
    self.currentThinking = currentThinking
    self.speeds = speeds
    self.currentSpeed = currentSpeed
    self.modelEnabled = modelEnabled
    self.thinkingEnabled = thinkingEnabled
    self.speedEnabled = speedEnabled
    self.maxHeight = maxHeight
    self.chooseModel = chooseModel
    self.chooseThinking = chooseThinking
    self.chooseSpeed = chooseSpeed
    self.allModels = allModels
    self.close = close
  }

  private var visibleModels: [SHModelOption] { query.isEmpty ? models : matches }

  private var stops: SHModelSettingsStops {
    SHModelSettingsStops(models: visibleModels.count, thinking: thinking.count, speeds: speeds.count)
  }

  private func search() {
    matches = SHModelSearch.results(query: query, in: searchModels, current: models.first(where: \.isCurrent)?.id)
    selection = 0
  }

  public var body: some View {
    let stops = stops
    ScrollViewReader { proxy in
      VStack(spacing: 0) {
        HStack(spacing: SH.Space.m) {
          Image(systemName: "magnifyingglass")
            .foregroundStyle(Color.sh.textTertiary)
          TextField("Search models", text: $query)
            .textFieldStyle(.plain)
            .font(.sh(.ui))
            .foregroundStyle(Color.sh.textPrimary)
            .focused($focused)
            .onKeyPress(.upArrow) {
              selection = stops.moved(selection, by: -1)
              if let selectionID { proxy.scrollTo(selectionID, anchor: .center) }
              return .handled
            }
            .onKeyPress(.downArrow) {
              selection = stops.moved(selection, by: 1)
              if let selectionID { proxy.scrollTo(selectionID, anchor: .center) }
              return .handled
            }
            .onKeyPress(.return) {
              chooseSelection()
              return .handled
            }
            .onKeyPress(.escape) {
              if scrub.cancel() { return .handled }
              close()
              return .handled
            }
            .accessibilityLabel("Search models")
        }
        .padding(.horizontal, SH.Space.m)
        .frame(height: SHComposerMetrics.modelSearchHeight)
        .overlay(alignment: .bottom) { SHHairline() }
        ScrollView {
          LazyVStack(spacing: 0) {
            SHMenuHeader("Model").id("model-header")
            if !query.isEmpty && matches.isEmpty {
              Text("No matching models").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                .padding(SH.Space.s)
            }
            modelRows(stops)
            if !thinking.isEmpty {
              SHHairline().padding(.vertical, SH.Space.xs)
              SHThinkingMeter(options: thinking, current: currentThinking, enabled: thinkingEnabled,
                              highlighted: highlighted(.thinking(0), in: stops, count: thinking.count),
                              scrub: $scrub, choose: chooseThinking)
                .padding(.horizontal, SH.Space.m)
            }
            if !speeds.isEmpty {
              SHHairline().padding(.vertical, SH.Space.xs)
              SHSpeedControl(options: speeds, current: currentSpeed, enabled: speedEnabled,
                             highlighted: highlighted(.speed(0), in: stops, count: speeds.count), choose: chooseSpeed)
                .padding(.horizontal, SH.Space.m)
                .id("Speed")
            }
          }
          .padding(SH.Space.s)
        }
        .scrollBounceBehavior(.basedOnSize)
      }
      .frame(width: SHComposerMetrics.modelSettingsWidth)
      .frame(maxHeight: maxHeight ?? (query.isEmpty ? nil : SHComposerMetrics.modelPickerMaxHeight))
      .fixedSize(horizontal: false, vertical: true)
      .shPopover()
      .task {
        await Task.yield()
        guard !Task.isCancelled else { return }
        focused = true
      }
      .onChange(of: query) { _, _ in
        search()
        proxy.scrollTo("model-header", anchor: .top)
      }
    }
    .accessibilityLabel("Model, thinking and speed")
    .onChange(of: searchModels) { _, _ in search() }
    .onChange(of: models) { _, _ in search() }
    .onChange(of: stops.count) { _, count in
      selection = min(selection, max(0, count - 1))
    }
  }

  /// The model rows and All models…, which share one enabled state.
  private func modelRows(_ stops: SHModelSettingsStops) -> some View {
    Group {
      ForEach(Array(visibleModels.enumerated()), id: \.element.id) { index, model in
        SHMenuRow(
          highlighted: selection == index, action: { if modelEnabled { chooseModel(model) } },
          onHover: { selection = index }
        ) {
          Text(model.title).font(.shMono(12)).foregroundStyle(Color.sh.textPrimary)
            .lineLimit(1).truncationMode(.middle)
          Spacer(minLength: SH.Space.m)
          if model.fast { SHFastBolt() }
          if model.isCurrent {
            Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
              .foregroundStyle(Color.sh.running)
          }
        }
        .id("model:\(model.id)")
        .accessibilityLabel(
          model.title + (model.isCurrent ? ", current" : "") + (model.fast ? ", offers Fast" : ""))
      }
      SHMenuRow(
        highlighted: selection == visibleModels.count, action: { if modelEnabled { allModels() } },
        onHover: { selection = visibleModels.count }
      ) {
        Text("All models…").font(.sh(.ui)).foregroundStyle(Color.sh.textSecondary)
        Spacer(minLength: 0)
        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
          .foregroundStyle(Color.sh.textTertiary)
      }
      .id("all-models")
    }
    .shEnabledOpacity(modelEnabled)
  }

  /// Which of `count` segments starting at `first` ↑↓ or the pointer is on, if any.
  private func highlighted(_ first: SHModelSettingsStops.Stop, in stops: SHModelSettingsStops, count: Int) -> Int? {
    let index = selection - stops.index(of: first)
    return (0..<count).contains(index) ? index : nil
  }

  /// Scroll targets name controls, not positions a search assigns to different rows.
  private var selectionID: String? {
    switch stops.stop(at: selection) {
    case .model(let index): "model:\(visibleModels[index].id)"
    case .allModels: "all-models"
    case .thinking(let index): "Thinking:\(thinking[index].id)"
    case .speed: "Speed"
    case nil: nil
    }
  }

  private func chooseSelection() {
    switch stops.stop(at: selection) {
    case .model(let index): if modelEnabled { chooseModel(visibleModels[index]) }
    case .allModels: if modelEnabled { allModels() }
    case .thinking(let index): if thinkingEnabled { chooseThinking(thinking[index].id) }
    case .speed(let index): if speedEnabled { chooseSpeed(speeds[index].id) }
    case nil: break
    }
  }
}
