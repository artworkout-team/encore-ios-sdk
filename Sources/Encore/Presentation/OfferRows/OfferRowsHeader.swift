// The dropdown's one-line header: title, offer count and chevron, one button. Tagged `offerRowsHeader`, so
// the skin's component of that name styles it, and it follows the rows' transparent or filled container.

import SwiftUI

/// The `.dropdown(header: .default)` header: one button that toggles the rows.
@available(iOS 17.0, *)
struct OfferRowsHeader: View {
    /// The skin component that styles it.
    static let component = "offerRowsHeader"
    /// Its height at the default text size; larger text grows it.
    static let minHeight: CGFloat = 48
    /// Its `accessibilityIdentifier`.
    static let identifier = "encore_offer_rows_header"

    let title: String?
    let count: Int
    let strings: SDKStrings
    let expanded: Bool
    let style: SkinComponentStyle?
    let transparent: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(resolvedTitle)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("\(count)")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                Image(systemName: "chevron.down")
                    .font(.subheadline.weight(.semibold))
                    .rotationEffect(.degrees(expanded ? 180 : 0))
            }
            .foregroundStyle(content)
            .padding(.horizontal, transparent ? 0 : 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: Self.minHeight)
            .background(background)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.label(title: resolvedTitle, count: count, strings: strings))
        .accessibilityValue(Self.state(expanded: expanded, strings: strings))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier(Self.identifier)
    }

    private var resolvedTitle: String { Self.title(title, strings: strings) }

    /// The host's title, else `offerRows.title`.
    static func title(_ title: String?, strings: SDKStrings) -> String {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? strings[.offerRowsTitle] : trimmed
    }

    /// The accessibility label, the plural `offerRows.headerLabel` for the count, with the title.
    static func label(title: String, count: Int, strings: SDKStrings) -> String {
        strings.plural(.offerRowsHeaderLabel, count: count).replacingOccurrences(of: "${title}", with: title)
    }

    /// The accessibility value, `offerRows.expanded` or `offerRows.collapsed`.
    static func state(expanded: Bool, strings: SDKStrings) -> String {
        strings[expanded ? .offerRowsExpanded : .offerRowsCollapsed]
    }

    private var radius: CGFloat { CGFloat(style?.cornerRadius ?? 12) }

    private var content: Color { Self.content(style: style, transparent: transparent, scheme: scheme) }

    /// The skin's ink was picked for its fill, so a transparent header, which drops the fill, draws `.primary`.
    static func content(style: SkinComponentStyle?, transparent: Bool, scheme: ColorScheme) -> Color {
        guard !transparent else { return .primary }
        return style?.contentColor.flatMap { color($0, scheme) } ?? .primary
    }

    @ViewBuilder
    private var background: some View {
        // Transparent rows: no fill and no border, so the header sits on the host's background like the rows.
        if !transparent {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(style?.fill.flatMap { Self.color($0, scheme) } ?? Color(.secondarySystemBackground))
                .overlay {
                    if let width = style?.borderWidth, width > 0, let border = style?.borderColor.flatMap({ Self.color($0, scheme) }) {
                        RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(border, lineWidth: width)
                    }
                }
        }
    }

    /// A skin colour (`#RRGGBB` or `#RRGGBBAA`) in this scheme.
    static func color(_ color: SkinColor, _ scheme: ColorScheme) -> Color? {
        let hex: String
        switch color {
        case .plain(let value): hex = value
        case .pair(let light, let dark): hex = scheme == .dark ? dark : light
        }
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6 || digits.count == 8, let value = UInt64(digits, radix: 16) else { return nil }
        let rgb = digits.count == 8 ? value >> 8 : value
        let alpha = digits.count == 8 ? Double(value & 0xFF) / 255 : 1
        return Color(.sRGB, red: Double(rgb >> 16 & 0xFF) / 255, green: Double(rgb >> 8 & 0xFF) / 255,
                     blue: Double(rgb & 0xFF) / 255, opacity: alpha)
    }
}
