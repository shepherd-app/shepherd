import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

// Settings search (MobileSettings): over page and row titles, from `SettingsCatalog` as the Mac's is. A hit opens its
// page; row hits can't deep-link to the row, so they open the page too.

enum SettingsSearch {
    /// The line under a hit that needs one (SplitPhoneSearch): what a harness that is on doesn't run yet, or where a space's
    /// row is.
    static func note(for row: String, on page: SettingsPage, harnesses: [HostSettings.Harness]) -> String? {
        switch (page, row) {
        case (.agents, SettingsCatalog.Row.profiles.title): HarnessSupport.note(.subagentProfiles, among: harnesses)
        case (.spaces, "Subagent profiles"): "In each space"
        default: nil
        }
    }

    /// The pages with a hit, each with its matching rows (empty when only the page's title did). Pi can offer instructions even
    /// without harnesses; without one, Models keeps the providers and Agents and Tools pi's settings.
    /// `harnessLayout` is whether the settings host draws pages that way (`SettingsStore.harnessLayout`), and `shown` which described
    /// rows it draws now.
    static func hits(for query: String, showsHooks: Bool, showsHarnesses: Bool = true, harnessLayout: Bool? = nil,
                     showsPi: Bool? = nil, showsMuse: Bool = false, showsCodex: Bool = false, showsAntigravity: Bool = false,
                     shown: SettingsCatalog.Shown = .everything) -> [(page: SettingsPage, rows: [String])] {
        let harnessLayout = harnessLayout ?? showsHarnesses
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return SettingsPage.allCases.compactMap { page in
            guard page != .muse || showsMuse else { return nil }
            guard page != .codex || showsCodex else { return nil }
            guard page != .antigravity || showsAntigravity else { return nil }
            guard page != .hooks || showsHooks else { return nil }
            guard page != .pi || (showsPi ?? showsHarnesses), (page != .kestrel && page != .claude) || showsHarnesses else { return nil }
            // Models keeps the providers only where no host offers harnesses (Pi would list them); the others follow the settings host.
            let older = page == .models ? !showsHarnesses : !harnessLayout
            let rows = SettingsCatalog.entries(on: page.catalog, for: .mobile, shown: shown, olderHost: older, accountsOnPi: showsHarnesses).filter { $0.matches(query) }.map(\.title)
            guard page.title.localizedCaseInsensitiveContains(query) || !rows.isEmpty else { return nil }
            return (page, rows)
        }
    }
}

/// The matching pages with their matching rows, each opening its page (beside the iPad's list, filling the
/// open one); or that nothing matched.
struct SettingsSearchResults: View {
    let hits: [(page: SettingsPage, rows: [String])]
    /// Settings ▸ Harnesses' rows, for what a harness that is on doesn't run yet.
    var harnesses: [HostSettings.Harness] = []
    let pad: Bool
    let selection: SettingsSelection
    let open: (SettingsPage, String?) -> Void

    var body: some View {
        if hits.isEmpty {
            SettingsFootnote("No settings match.")
        } else {
            ForEach(hits, id: \.page) { page, rows in
                SettingsSection(page.title) {
                    SHListCard {
                        if rows.isEmpty {
                            Button { open(page, nil) } label: {
                                SettingsRow(page.title, chevron: !pad, selected: pad && selection.isSelected(page))
                            }
                            .buttonStyle(.shRow(radius: 0))
                        } else {
                            ForEach(rows, id: \.self) { row in
                                Button { open(page, row) } label: {
                                    SettingsRow(row, subtitle: SettingsSearch.note(for: row, on: page, harnesses: harnesses), chevron: !pad,
                                                selected: pad && selection.isSelected(page, row: row))
                                }
                                .buttonStyle(.shRow(radius: 0))
                            }
                        }
                    }
                }
            }
        }
    }
}
