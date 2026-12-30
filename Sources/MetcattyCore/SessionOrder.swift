// Metcatty — GPL-3.0-or-later.
import Foundation

/// Ordering rules of the sidebar's session list. The list shows two groups
/// (main window, then detached windows) backed by one array.
public enum SessionOrder {
    /// Moves items inside one group; items outside the group keep their slots.
    /// `source` / `destination` are offsets within the group, with the
    /// semantics of SwiftUI's `onMove` (destination counts before removal).
    public static func move<T>(_ items: [T], inGroup: (T) -> Bool, from source: IndexSet, to destination: Int) -> [T] {
        let slots = items.indices.filter { inGroup(items[$0]) }
        let group = slots.map { items[$0] }
        guard source.allSatisfy(group.indices.contains), (0...group.count).contains(destination) else { return items }
        let moved = source.map { group[$0] }
        let before = group.indices.filter { $0 < destination && !source.contains($0) }.map { group[$0] }
        let after = group.indices.filter { $0 >= destination && !source.contains($0) }.map { group[$0] }
        var result = items
        for (slot, item) in zip(slots, before + moved + after) { result[slot] = item }
        return result
    }

    /// Items displayed below `item` (empty when it is last or missing).
    public static func below<T: Equatable>(_ item: T, in displayed: [T]) -> [T] {
        guard let idx = displayed.firstIndex(of: item) else { return [] }
        return Array(displayed[(idx + 1)...])
    }
}
