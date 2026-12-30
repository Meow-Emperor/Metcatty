// Metcatty — GPL-3.0-or-later.
import Foundation

/// Sizes of a two-part split that adapts to its width: side by side while both
/// parts fit, otherwise one above the other.
public enum SplitMetrics {
    public static func isStacked(width: Double, minFirst: Double, minSecond: Double) -> Bool {
        width < minFirst + minSecond
    }

    /// Length of the first part along the split axis. `fraction` is the
    /// position the user dragged the divider to; until then the second part
    /// gets `idealSecond` (at most half), or half of the space.
    public static func firstLength(available: Double, fraction: Double?, idealSecond: Double?,
                                   minFirst: Double, minSecond: Double) -> Double {
        let space = max(0, available)
        // Not even the minimums fit: shrink both, never overflow.
        guard space > minFirst + minSecond else { return space * minFirst / (minFirst + minSecond) }
        let wanted = fraction.map { $0 * space } ?? max(space / 2, space - (idealSecond ?? space))
        return min(max(wanted, minFirst), space - minSecond)
    }

    /// Lengths of any number of panes sharing `available` by weight. They are
    /// whole points and always add up to the available space; panes get at
    /// least `minimum`, or equal parts when there is no room for that.
    public static func lengths(available: Double, weights: [Double], minimum: Double) -> [Double] {
        guard !weights.isEmpty else { return [] }
        let space = max(0, available)
        var exact = [Double](repeating: space / Double(weights.count), count: weights.count)
        if space > minimum * Double(weights.count) {
            // Panes below the minimum are fixed there, the others share the rest.
            var flexible = Set(weights.indices)
            var rest = space
            while !flexible.isEmpty {
                let total = flexible.reduce(0) { $0 + max(weights[$1], 0.0001) }
                for i in flexible { exact[i] = rest * max(weights[i], 0.0001) / total }
                let small = flexible.filter { exact[$0] < minimum }
                if small.isEmpty { break }
                for i in small { exact[i] = minimum }
                rest -= minimum * Double(small.count)
                flexible.subtract(small)
            }
        }
        // Round the edges, not the lengths, so no gap adds up.
        var edge = 0.0, rounded = 0.0
        return exact.indices.map { i in
            edge += exact[i]
            let next = i == exact.count - 1 ? space : min(edge.rounded(), space)
            defer { rounded = next }
            return next - rounded
        }
    }

    /// Moves the divider after pane `index` so that this pane becomes `length`
    /// long. Only its two neighbours change.
    public static func moveDivider(after index: Int, to length: Double, lengths: [Double], minimum: Double) -> [Double] {
        guard index >= 0, index + 1 < lengths.count else { return lengths }
        let both = lengths[index] + lengths[index + 1]
        guard both > minimum * 2 else { return lengths }
        var result = lengths
        result[index] = min(max(length, minimum), both - minimum)
        result[index + 1] = both - result[index]
        return result
    }
}
