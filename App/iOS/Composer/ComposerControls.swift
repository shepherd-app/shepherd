import SwiftUI
import PhotosUI
import ShepherdUI
import ShepherdRemote
import ShepherdCore

/// The + beside the field (the boards' `.gt-att`): a menu of Photos and Files, where images come from, and Commands, which puts a
/// slash in an empty field. Up to the images a message still has room for are taken, resized for the send as they arrive
/// (`ComposerState.attach`). Pasting into the field and dropping on the composer reach the same place (`ComposerImageInput`).
struct AttachButton: View {
    let state: ComposerState
    let enabled: Bool
    /// The host takes images: Photos and Files are offered.
    var offersImages = true
    /// Opens the command list; nil where the thread has no commands.
    var commands: (() -> Void)?
    @State private var items: [PhotosPickerItem] = []
    @State private var choosingPhotos = false
    @State private var choosingFiles = false

    var body: some View {
        let canAttach = offersImages && enabled && state.room > 0 && state.pendingImports == 0
        Menu {
            if offersImages {
                Button("Photos", systemImage: "photo.on.rectangle") { choosingPhotos = true }
                    .disabled(!canAttach)
                Button("Files", systemImage: "folder") { choosingFiles = true }
                    .disabled(!canAttach)
            }
            if let commands {
                Button("Commands", systemImage: "slash.circle", action: commands)
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: SHTouchComposerMetrics.plusGlyph, weight: .light))
                .foregroundStyle(Color.sh.textSecondary)
                .frame(width: SHTouchComposerMetrics.attachSize, height: SHTouchComposerMetrics.attachSize)
                .contentShape(Rectangle())
                .shTouchTarget(height: SHTouchComposerMetrics.attachSize, width: SHTouchComposerMetrics.attachSize)
        }
        .disabled(!canAttach && commands == nil)
        .accessibilityLabel(commands == nil ? "Attach images" : "Attach and commands")
        .photosPicker(isPresented: $choosingPhotos, selection: $items, maxSelectionCount: max(1, state.room), matching: .images, photoLibrary: .shared())
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            Task { await state.attach(files: urls) }
        }
        .onChange(of: items) { _, picked in
            guard !picked.isEmpty else { return }
            items = []
            state.pendingImports += 1
            Task {
                defer { state.pendingImports -= 1 }
                state.attachmentError = nil
                let pixels = MobileLayout.attachmentThumbnailPixels
                var errors: [String] = []
                var failures = 0
                // One original at a time: each is resized off the main thread and released before the next loads.
                for (index, item) in picked.enumerated() {
                    guard state.room > 0 else {
                        errors.append(NativeImagePreparation.Failure.full.description)
                        break
                    }
                    guard let data = try? await item.loadTransferable(type: Data.self) else {
                        failures += 1
                        continue
                    }
                    let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "png"
                    let name = picked.count == 1 ? "Photo.\(ext)" : "Photo \(index + 1).\(ext)"
                    let prepared = await Task.detached(priority: .userInitiated) { ComposerState.prepare(data, name: name, thumbnailPixels: pixels) }.value
                    if let error = state.append(prepared) { errors.append(error) }
                }
                if failures > 0 { errors.append("\(failures) image(s) couldn't be loaded. Select them again to retry.") }
                if !errors.isEmpty { state.attachmentError = errors.joined(separator: " ") }
            }
        }
    }
}

/// The model chip (the boards' `.md`): the current model in 13pt `textSecondary`, then the thinking level where the pill has room
/// for it (iPad, iPhone Duo open), then a chevron. It opens the picker sheet when the agent can change model, and is plain text
/// otherwise. The harness stays visible even when the model name truncates.
struct ModelChip: View {
    let harness: AgentEngine?
    let model: String?
    /// The thinking level's title, drawn after the name.
    var thinking: String?
    let canChange: Bool
    let open: () -> Void

    var body: some View {
        // What its harness calls it, where a listing said; else the id without its provider.
        let name = model.flatMap { ModelNames.shared.name(of: $0) }
        let title = model.map { NativeModelChoices.chipTitle($0, name: name) } ?? "Model"
        let identity = harness.map { HarnessModelPicker.name(of: $0) + ", " } ?? ""
        Button(action: open) {
            HStack(spacing: SH.Space.xs) {
                if let harness { SHComposerHarnessMark(id: harness.rawValue) }
                Text(title).lineLimit(1).truncationMode(.middle)
                if let thinking { Text(thinking).foregroundStyle(Color.sh.textTertiary).lineLimit(1) }
                if canChange { SHChipChevron() }
            }
            .font(.shSans(SHTouchComposerMetrics.chipSize))
            .foregroundStyle(Color.sh.textSecondary)
            .padding(.horizontal, SH.Space.xs)
            .frame(minHeight: SHTouchComposerMetrics.attachSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canChange)
        .accessibilityLabel("Model, \(identity)\(name ?? model ?? title)" + (thinking.map { ", thinking \($0)" } ?? ""))
        .accessibilityHint(canChange ? "Choose the agent's model, thinking level and speed" : "")
    }
}
