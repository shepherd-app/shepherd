import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What Changes says above its files (BaseSync boards): the totals; the branch against its own upstream with its pull request and
/// Update; then what it is compared with. A host takes pull, push and repair from its own Mac only, so those are named here, not offered.
struct ReviewBranchCards: View {
    let store: ReviewStore
    let branch: String?
    /// iPad: the base picker opens on the compare row. The phone's screen presents its own sheet.
    var popover: ReviewPresentation? = nil
    let pickBase: () -> Void
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let status = BranchStatusStore.of(store.ref)
        let host = hosts.host(store.ref.host)
        VStack(alignment: .leading, spacing: SH.Space.l) {
            head
            if let branch {
                SHListCard {
                    branchRow(branch, sync: status.status?.sync.map(BranchSyncPresentation.init), host: host)
                    BranchStatusRows(ref: store.ref, store: status, host: host, inCard: true)
                }
            }
            if store.usesChanges, store.overview?.repository != nil {
                SHListCard {
                    compareRow.modifier(ChangesBasePopover(store: store, presentation: popover))
                    if let reset = store.comparisonReset {
                        Button { store.pick(reset.scope) } label: {
                            TouchCardRow { Text(reset.title).font(.sh(.ui, weight: .medium)) } trailing: { EmptyView() }
                        }
                        .buttonStyle(.shRow(radius: 0))
                        .accessibilityHint("Changes only what is compared")
                    }
                }
            }
        }
        .task(id: host?.session) { await status.load(host) }
    }

    private var head: some View {
        let sh = Color.sh
        let totals = store.totals
        let title = store.missingBase != nil || !store.loaded ? "Changes" : totals.files == 0 ? "No changes" : totals.filesText
        let note = store.reviewsBase ? changesUncommittedNote(store.overview).map { $0.prefix(1).uppercased() + $0.dropFirst() }
            : totals.viewed > 0 ? totals.viewedText : nil
        return VStack(alignment: .leading, spacing: SH.Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                Text(title).font(.shSans(MobileLayout.touchTitleFont, .bold)).foregroundStyle(sh.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                if totals.files > 0 { SHDiffStat(added: totals.added, removed: totals.removed, font: .shSans(MobileLayout.touchBodyFont)) }
            }
            if let note { Text(note).font(.shSans(MobileLayout.touchDetailFont)).foregroundStyle(sh.textSecondary) }
        }
        .padding(.horizontal, SH.Space.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func branchRow(_ branch: String, sync: BranchSyncPresentation?, host: MobileHost?) -> some View {
        TouchCardRow {
            Text(branch).font(.sh(.code)).lineLimit(1).truncationMode(.middle)
            if let sync {
                Text(sync.label).font(.shSans(MobileLayout.touchDetailFont)).foregroundStyle(Color.sh.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } trailing: {
            if let sync, let action = sync.action, let host {
                Text("\(action.title.replacingOccurrences(of: "…", with: "")) on \(host.name)")
                    .font(.shSans(MobileLayout.touchDetailFont)).foregroundStyle(Color.sh.textTertiary)
            }
        }
        .accessibilityElement(children: .combine)
        .contextMenu { Button("Copy Branch Name", systemImage: "doc.on.doc") { UIPasteboard.general.string = branch } }
    }

    private var compareRow: some View {
        let base = comparedBase
        return Button(action: pickBase) {
            TouchCardRow {
                Text(base == nil ? "Compare with…" : "Compared with").font(.sh(.ui, weight: .medium))
            } trailing: {
                if let base {
                    Text(base).font(.sh(.mono)).foregroundStyle(Color.sh.textSecondary).lineLimit(1).truncationMode(.middle)
                }
                Image(systemName: "chevron.right").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).accessibilityHidden(true)
            }
        }
        .buttonStyle(.shRow(radius: 0))
        .accessibilityHint("Chooses the branch to compare with")
    }

    private var comparedBase: String? {
        guard store.scope?.kind == .branch else { return nil }
        return store.missingBase ?? store.base
    }
}

/// A 52pt row of a touch card: a title over its note, then what trails it.
struct TouchCardRow<Title: View, Trailing: View>: View {
    @ViewBuilder let title: Title
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: SH.Space.m) {
            VStack(alignment: .leading, spacing: SH.Space.xxs) { title }
                .foregroundStyle(Color.sh.textPrimary)
                .layoutPriority(1)
            Spacer(minLength: SH.Space.m)
            trailing
        }
        .padding(.horizontal, MobileLayout.settingsRowInset)
        .padding(.vertical, MobileLayout.settingsRowPadding)
        .frame(maxWidth: .infinity, minHeight: MobileLayout.settingsRowHeight, alignment: .leading)
        .contentShape(Rectangle())
    }
}
