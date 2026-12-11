// The rows' height from the rows they drew (design section 3, "Sizing contract"): whole rows plus a peek,
// measured again whenever a row's frame changes, so it follows Dynamic Type.

import SwiftUI

/// The offer cells' frames in the rows' own space, by campaign id.
struct OfferRowFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct OfferRowsSpaceKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var sduiOfferRowsSpace: String? {
        get { self[OfferRowsSpaceKey.self] }
        set { self[OfferRowsSpaceKey.self] = newValue }
    }
}

/// Reports one offer cell's frame when embedded rows ask for it; nothing in the sheet.
struct OfferRowFrameReporter: ViewModifier {
    let space: String?
    let id: String

    func body(content: Content) -> some View {
        if let space {
            content.background(GeometryReader { proxy in
                Color.clear.preference(key: OfferRowFramesKey.self, value: [id: proxy.frame(in: .named(space))])
            })
        } else {
            content
        }
    }
}

enum OfferRowsSizing {
    /// A visual row: grid cells that overlap by more than half the shorter one are one row.
    struct Row: Equatable {
        var minY: CGFloat
        var maxY: CGFloat
        var height: CGFloat { maxY - minY }
    }

    /// What the view draws at a given content height.
    struct Layout: Equatable {
        let height: CGFloat
        let scrolls: Bool
        /// The see-all modes: rows are cut here and a "See all" row follows.
        var seeAllCut: CGFloat? = nil
    }

    static func rows(_ frames: [CGRect]) -> [Row] {
        var rows: [Row] = []
        for frame in frames.sorted(by: { $0.minY < $1.minY }) where frame.height > 0 {
            // A grid line centres cards of unequal height, so their tops differ (Android `visualRows`).
            if let last = rows.last, min(last.maxY, frame.maxY) - max(last.minY, frame.minY) > min(last.height, frame.height) / 2 {
                rows[rows.count - 1] = Row(minY: min(last.minY, frame.minY), maxY: max(last.maxY, frame.maxY))
            } else {
                rows.append(Row(minY: frame.minY, maxY: frame.maxY))
            }
        }
        return rows
    }

    /// The whole rows and the peek fraction: a whole number peeks 0.4; a fraction is clamped to 0.3...0.6.
    static func split(_ maxVisibleRows: Double) -> (whole: Int, peek: Double) {
        // Clamped before the Int conversion, which traps on infinity or NaN.
        let value = maxVisibleRows.isFinite ? min(max(1, maxVisibleRows), 1000) : 1000
        let whole = Int(value.rounded(.down))
        let fraction = value - Double(whole)
        return (whole, fraction < 0.001 ? 0.4 : min(max(fraction, 0.3), 0.6))
    }

    /// The cap: `whole` rows and the gaps between them, the gap to the next row, and `peek` of it.
    static func cap(rows: [Row], maxVisibleRows: Double) -> CGFloat? {
        let (whole, peek) = split(maxVisibleRows)
        guard rows.count > whole else { return nil }
        let next = rows[whole]
        return next.minY + CGFloat(peek) * next.height
    }

    static func layout(content: CGFloat, rows: [Row], maxVisibleRows: Double, maxHeight: CGFloat?,
                       overflow: EncoreOfferRows.Overflow) -> Layout {
        switch overflow {
        case .grow:
            return Layout(height: content, scrolls: false)
        case .seeAll:
            let whole = split(maxVisibleRows).whole
            guard rows.count > whole else { return Layout(height: content, scrolls: false) }
            return Layout(height: rows[whole - 1].maxY, scrolls: false, seeAllCut: rows[whole - 1].maxY)
        case .scroll:
            var limit = cap(rows: rows, maxVisibleRows: maxVisibleRows) ?? .infinity
            if let maxHeight { limit = min(limit, maxHeight) }
            guard content > limit else { return Layout(height: content, scrolls: false) }
            // Within a quarter row of fitting: grow, because an inner scroll that moves a few points is worse.
            let rowHeight = rows.map(\.height).max() ?? 0
            if content - limit < rowHeight * 0.25, content <= (maxHeight ?? .infinity) { return Layout(height: content, scrolls: false) }
            return Layout(height: limit, scrolls: true)
        }
    }
}
