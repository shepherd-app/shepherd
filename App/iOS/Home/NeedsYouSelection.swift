import Foundation

/// Which question the iPad Needs you split holds open as items arrive and leave.
///
/// The first shown question is latched immediately so a newer question arriving ahead of it never
/// replaces the one the person is reading or about to answer. Only when the latched question leaves
/// the list (answered or resolved) does selection advance to the next item.
enum NeedsYouSelection {
    static func current<Item: Identifiable>(chosen: String?, in items: [Item]) -> Item? where Item.ID == String {
        if let chosen, let match = items.first(where: { $0.id == chosen }) { return match }
        return items.first
    }

    static func latch<Item: Identifiable>(chosen: String?, in items: [Item]) -> String? where Item.ID == String {
        current(chosen: chosen, in: items)?.id
    }
}
