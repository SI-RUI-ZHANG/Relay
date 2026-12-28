import Foundation

/// Where each account row sits, with or without one of them being dragged.
struct RowStack {
    static let limit: CGFloat = 455
    /// How much of the first visible row may be hidden at the end of the list: its separator,
    /// which would double the line under the header, and some of the blank space below that.
    static let trim: ClosedRange<CGFloat> = 1...8

    /// The heights that the rows ask for, and those they get.
    private let natural: [CGFloat]
    let heights: [CGFloat]
    /// The visible height. A longer list ends at the edge of a row instead of cutting through one.
    let viewport: CGFloat

    init(heights natural: [CGFloat]) {
        let edges = natural.reduce(into: [0]) { $0.append($0[$0.count - 1] + $1) }
        let screen = edges.lastIndex { $0 <= Self.limit } ?? 0
        self.natural = natural
        viewport = screen > 0 ? edges[screen] : min(edges[natural.count], Self.limit)
        heights =
            screen > 0 && screen < natural.count ? Self.balance(natural, edges: edges, after: screen) : natural
    }

    /// A longer list should rest on whole rows at its end too, but rows of different heights rarely
    /// fill the same screen twice. Share the difference, in whole points, among the rows that only
    /// the last screen shows. Any row could come first there; take the one that needs the smallest
    /// change per row, and prefer loosening rows to tightening them.
    private static func balance(_ rows: [CGFloat], edges: [CGFloat], after screen: Int) -> [CGFloat] {
        let end = edges[rows.count] - edges[screen]
        let options = rows.indices.lazy.map { first in
            let hidden = end - edges[first]
            let shared = max(screen, first)..<rows.count
            let step = (min(max(hidden, trim.lowerBound), trim.upperBound) - hidden) / CGFloat(shared.count)
            return (shared: shared, step: step, cost: max(step, -2 * step))
        }
        // Prefer a partially visible top row to clipping a meter or retry at the bottom.
        guard let best = options.filter({ abs($0.step) <= trim.upperBound }).min(by: { $0.cost < $1.cost }) else {
            return rows
        }
        var result = rows
        for (count, row) in best.shared.enumerated() {
            result[row] += (best.step * CGFloat(count + 1)).rounded() - (best.step * CGFloat(count)).rounded()
        }
        return result
    }

    var total: CGFloat { heights.reduce(0, +) }
    var scrolls: Bool { total > viewport }
    private func top(_ index: Int) -> CGFloat { heights.prefix(index).reduce(0, +) }

    /// Keep the row inside the list and find the slot it would drop into. Compare its leading
    /// *edge* with the other midpoints: the center of a tall row can never pass a shorter one
    /// at either end of the list.
    func drag(_ index: Int, by translation: CGFloat) -> (top: CGFloat, slot: Int) {
        let upper = max(0, min(top(index) + translation, total - heights[index]))
        let lower = upper + heights[index]
        var slot = 0, y: CGFloat = 0
        for (other, height) in heights.enumerated() {
            let middle = y + height / 2
            if other < index ? upper > middle : other > index && lower > middle { slot += 1 }
            y += height
        }
        return (upper, slot)
    }

    /// Keep destination slots separate from the live pointer position.
    func layout(moving index: Int? = nil, to slot: Int = 0) -> (
        places: [(top: CGFloat, height: CGFloat)], slots: [CGFloat]
    ) {
        var order = Array(heights.indices)
        var slots = heights
        if let index, index != slot {
            order.insert(order.remove(at: index), at: slot)
            slots = RowStack(heights: order.map { natural[$0] }).heights
        }
        var result = heights.map { (top: CGFloat(0), height: $0) }, y: CGFloat = 0
        for (row, height) in zip(order, slots) {
            result[row] = (y, height)
            y += height
        }
        return (result, slots)
    }
}
