import SwiftUI

#Preview("Model settings button") {
  SHPreviewBoth {
    VStack(alignment: .leading, spacing: SH.Space.m) {
      Button {
      } label: {
        SHModelSettingsLabel(model: "claude-opus", thinking: "Medium")
      }
      .buttonStyle(.shComposerChip())
      Button {
      } label: {
        SHModelSettingsLabel(model: "gpt-6.1-sol", thinking: "Extra high", fast: true)
      }
      .buttonStyle(.shComposerChip())
      Button {
      } label: {
        SHModelSettingsLabel(model: "gpt-6.1-sol", fast: true)
      }
      .buttonStyle(.shComposerChip())
      Button {
      } label: {
        SHModelSettingsLabel(model: "claude-haiku")
      }
      .buttonStyle(.shComposerChip())
      Button {
      } label: {
        SHComposerBranchLabel(branch: "agent/swiftui-previews", changes: 3)
      }
      .buttonStyle(.shComposerChip())
    }
  }
}
