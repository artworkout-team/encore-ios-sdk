// Where offers draw: the sheet, or embedded offer rows in the host's layout. Rows stamp their events
// and skip the sheet-only effects (design section 2, "Audit before code").

import Foundation

internal enum OfferRenderSurface: Equatable {
    case sheet
    /// `rowContainer` is `transparent` or `filled`; `blockLayout` is `grid` or `carousel` for a grid block, else nil.
    case embedded(rowContainer: String, blockLayout: String?)

    var isEmbedded: Bool { self != .sheet }

    /// The wire `surface` value, nil for the sheet.
    var eventValue: String? { isEmbedded ? "embedded" : nil }

    var rowContainer: String? {
        if case .embedded(let container, _) = self { return container }
        return nil
    }

    var blockLayout: String? {
        if case .embedded(_, let layout) = self { return layout }
        return nil
    }
}
