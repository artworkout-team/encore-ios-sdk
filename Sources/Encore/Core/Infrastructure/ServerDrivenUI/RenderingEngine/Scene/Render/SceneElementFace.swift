// `element` textures (scene-v1 §25.5): an SDUI subtree drawn once per card with that card's offer bindings,
// through the same renderer as the 2D layer, so a revealed card and its pager card are one design.

#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
import UIKit

@MainActor
enum SceneElementFace {
    /// The most pixels one card face renders to: the parser allows 4096 points a side at scale 4, once per card.
    nonisolated static let maxPixels = 2048 * 2048

    /// `scale`, lowered so `size` times it stays within `maxPixels`.
    nonisolated static func clampedScale(size: CGSize, scale: CGFloat) -> CGFloat {
        let points = size.width * size.height
        guard points.isFinite, points > 0, scale.isFinite, scale > 0 else { return 1 }
        return min(scale, (CGFloat(maxPixels) / points).squareRoot())
    }

    /// Draws `element` at `size` points times `scale` for the offer at `rank`, with `values` merged into the
    /// render's values (`valueKey` text, colour bindings). nil when the element does not decode.
    /// `fonts` are the variant's: the face decodes inside them, so its `asset:` texts draw what the 2D layer draws.
    static func render(
        _ element: SceneJSON, size: CGSize, scale: CGFloat, offers: [Offer], rank: Int,
        values: [String: String], offerContext: OfferContext, fonts: SDUIAssetFonts = .empty
    ) -> UIImage? {
        guard #available(iOS 17.0, *) else { return nil }
        guard let decoded = decode(element, fonts: fonts) else {
            Logger.warn(.presentation, "[SCENE] element texture does not decode as an SDUI element")
            return nil
        }
        let context = SDUIContext(offers: offers, currentIndex: offers.indices.contains(rank) ? rank : nil,
                                  offerContext: offerContext, onAction: { _, _ in })
        context.values = values
        let offer = offers.indices.contains(rank) ? offers[rank] : nil
        let view = SDUIElementRenderer(element: decoded, context: context, offer: offer)
            .frame(width: size.width, height: size.height)
            .environment(\.sduiColorValues, values)
        let renderer = ImageRenderer(content: view)
        renderer.scale = clampedScale(size: size, scale: scale)
        renderer.isOpaque = false
        return renderer.uiImage
    }

    /// The element as an SDUI tree, decoded in the variant's `fonts`.
    nonisolated static func decode(_ element: SceneJSON, fonts: SDUIAssetFonts) -> SDUIElement? {
        guard let data = element.encoded() else { return nil }
        return SDUIAssetFontScope.decoding(fonts) { try? JSONDecoder().decode(SDUIElement.self, from: data) }.value
    }
}
#endif
