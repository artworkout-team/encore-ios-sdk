//
//  SDUIStyle.swift
//  Encore
//
//  SDUI styling types - colors, fonts, padding, frame, shadows
//

import CoreText
import SwiftUI

// MARK: - Color System

/// Semantic colors that adapt to dark/light mode
enum SDUISemanticColor: String, Decodable {
    case label
    case secondaryLabel
    case tertiaryLabel
    case systemBackground
    case secondarySystemBackground
    case systemGroupedBackground
    case secondarySystemGroupedBackground
    case separator
    case tertiarySystemFill
    
    var uiColor: UIColor {
        switch self {
        case .label: return .label
        case .secondaryLabel: return .secondaryLabel
        case .tertiaryLabel: return .tertiaryLabel
        case .systemBackground: return .systemBackground
        case .secondarySystemBackground: return .secondarySystemBackground
        case .systemGroupedBackground: return .systemGroupedBackground
        case .secondarySystemGroupedBackground: return .secondarySystemGroupedBackground
        case .separator: return .separator
        case .tertiarySystemFill: return .tertiarySystemFill
        }
    }
    
    var color: Color {
        Color(uiColor)
    }
}

/// A variant colour: a hex, an Apple semantic, an `Appearance` token, or a values `binding` with a fallback.
/// Any form may carry `opacity`/`lighten`/`darken` transforms as sibling keys.
struct SDUIColor {
    /// Optional post-resolution transforms. Applied in order: lighten/darken
    /// (mix toward white/black), then opacity. Authored as sibling keys on the
    /// color object so any form can be tinted from JSON.
    struct Transforms: Equatable {
        var opacity: Double?
        var lighten: Double?
        var darken: Double?

        var isIdentity: Bool { opacity == nil && lighten == nil && darken == nil }
    }

    indirect enum Base {
        case hex(String)
        case semantic(SDUISemanticColor)
        case appearance(SDUIAppearanceColor)
        case binding(key: String, fallback: SDUIColor?)
    }

    var base: Base
    var transforms: Transforms

    init(base: Base, transforms: Transforms = Transforms()) {
        self.base = base
        self.transforms = transforms
    }

    // Convenience constructors preserve the original `.hex(_)` / `.semantic(_)`
    // / `.appearance(_)` call-site spelling used throughout the codebase.
    static func hex(_ value: String) -> SDUIColor { SDUIColor(base: .hex(value)) }
    static func semantic(_ value: SDUISemanticColor) -> SDUIColor { SDUIColor(base: .semantic(value)) }
    static func appearance(_ value: SDUIAppearanceColor) -> SDUIColor { SDUIColor(base: .appearance(value)) }
    static func binding(key: String, fallback: SDUIColor? = nil) -> SDUIColor {
        SDUIColor(base: .binding(key: key, fallback: fallback))
    }

    /// Resolves against `appearance` with no values, so a binding takes its fallback (or `.clear`).
    func resolved(in appearance: Appearance) -> Color {
        resolved(in: appearance, values: nil)
    }

    /// Full resolver: resolves the base color (including data bindings against
    /// `values`) then applies any transforms.
    func resolved(in appearance: Appearance, values: [String: String]?) -> Color {
        var transforms = transforms
        // A node's opacity fades only the text-colour fallback of `secondary`/`track`, never a
        // colour the publisher set.
        if case .appearance(let token) = base, appearance.isPublisherSet(token) { transforms.opacity = nil }
        return Self.applyTransforms(transforms, to: baseColor(in: appearance, values: values))
    }

    /// `resolved(in:values:)` for a colour drawn as text: an `.accent` base takes the appearance's `accentText`,
    /// including one reached through an unbound `binding`'s fallback.
    func resolvedAsText(in appearance: Appearance, values: [String: String]?) -> Color {
        switch base {
        case .appearance(.accent):
            guard let accentText = appearance.accentText else { break }
            return Self.applyTransforms(transforms, to: accentText)
        case .binding(let key, let fallback?) where (values?[key] ?? "").isEmpty:
            return Self.applyTransforms(transforms, to: fallback.resolvedAsText(in: appearance, values: values))
        default:
            break
        }
        return resolved(in: appearance, values: values)
    }

    private func baseColor(in appearance: Appearance, values: [String: String]?) -> Color {
        switch base {
        case .hex(let hexString):
            return Color(hex: hexString)
        case .semantic(let semanticColor):
            return appearance.semanticColor(semanticColor)
        case .appearance(let token):
            return appearance.color(for: token)
        case .binding(let key, let fallback):
            if let values, let hex = values[key], !hex.isEmpty {
                return Color(hex: hex)
            }
            // Fall back gracefully — never crash, never leave undefined.
            return fallback?.resolved(in: appearance, values: values) ?? .clear
        }
    }

    /// Applies lighten/darken (mix toward white/black in sRGB) then opacity.
    private static func applyTransforms(_ t: Transforms, to color: Color) -> Color {
        guard !t.isIdentity else { return color }
        var result = color
        if let lighten = t.lighten, lighten > 0 {
            result = result.sduiMixed(with: .white, amount: min(1, lighten))
        }
        if let darken = t.darken, darken > 0 {
            result = result.sduiMixed(with: .black, amount: min(1, darken))
        }
        if let opacity = t.opacity {
            result = result.opacity(max(0, min(1, opacity)))
        }
        return result
    }
}

extension SDUIColor: Decodable {
    private enum CodingKeys: String, CodingKey {
        case hex, semantic, appearance, binding
        case opacity, lighten, darken
    }

    /// Payload for `{"binding": {"key": "...", "fallback": {...}}}` or the
    /// shorthand `{"binding": "contextKey"}`.
    private struct BindingData: Decodable {
        let key: String
        let fallback: SDUIColor?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let transforms = Transforms(
            opacity: try container.decodeIfPresent(Double.self, forKey: .opacity),
            lighten: try container.decodeIfPresent(Double.self, forKey: .lighten),
            darken: try container.decodeIfPresent(Double.self, forKey: .darken)
        )

        let base: Base
        if let hexValue = try? container.decode(String.self, forKey: .hex) {
            base = .hex(hexValue)
        } else if let semanticValue = try? container.decode(SDUISemanticColor.self, forKey: .semantic) {
            base = .semantic(semanticValue)
        } else if let appearanceToken = try? container.decode(SDUIAppearanceColor.self, forKey: .appearance) {
            base = .appearance(appearanceToken)
        } else if let bindingKey = try? container.decode(String.self, forKey: .binding) {
            base = .binding(key: bindingKey, fallback: nil)
        } else if let bindingData = try? container.decode(BindingData.self, forKey: .binding) {
            base = .binding(key: bindingData.key, fallback: bindingData.fallback)
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "SDUIColor must have 'hex', 'semantic', 'appearance', or 'binding' key"
                )
            )
        }

        self.init(base: base, transforms: transforms)
    }
}

// MARK: - Typography

extension SDUIFont {
    private enum CodingKeys: String, CodingKey { case size, weight, monospacedDigits, tracking, family }

    /// `weight` may be left out (regular), as the shared range table's cases write a font. `family` reads
    /// in a trigger mount, where the host writes it; a sheet reads the skin's role marker (`encore:body`),
    /// resolved to the app family the decode carries, or a hosted `asset:<id>`, resolved in the variant's fonts.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let triggerMount = decoder.isTriggerMount
        let family = try? container.decodeIfPresent(String.self, forKey: .family)
        let assetId = family.flatMap(SDUIAssetFonts.id(of:))
        self.init(
            size: try container.decode(CGFloat.self, forKey: .size),
            weight: try container.decodeIfPresent(SDUIFontWeight.self, forKey: .weight) ?? .regular,
            monospacedDigits: try container.decodeIfPresent(Bool.self, forKey: .monospacedDigits),
            tracking: try container.decodeIfPresent(CGFloat.self, forKey: .tracking),
            // A trigger never loads a hosted font: `asset:` there draws the system font.
            family: triggerMount ? (assetId == nil ? try container.decodeIfPresent(String.self, forKey: .family) : nil)
                : family.flatMap { SheetFontRoles.isMarker($0) ? SheetFontRoles.family(for: $0, in: decoder.sheetFontRoles) : nil },
            asset: triggerMount ? nil : assetId.map { SDUIAssetFontScope.current?.resolve($0) ?? SDUIAssetFontRef(id: $0, sha256: nil) }
        )
    }
}

enum SDUIFontWeight: String, Decodable {
    case ultraLight, thin, light, regular, medium, semibold, bold, heavy, black
    
    var fontWeight: Font.Weight {
        switch self {
        case .ultraLight: return .ultraLight
        case .thin: return .thin
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        case .black: return .black
        }
    }

    /// UIKit counterpart, for the places that need font METRICS (natural line
    /// height) rather than a SwiftUI `Font` — SwiftUI exposes no metrics.
    var uiFontWeight: UIFont.Weight {
        switch self {
        case .ultraLight: return .ultraLight
        case .thin: return .thin
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        case .black: return .black
        }
    }
}

struct SDUIFont: Decodable, Equatable {
    let size: CGFloat
    let weight: SDUIFontWeight
    /// Fixed-width digits, so a ticking clock does not jitter.
    var monospacedDigits: Bool?
    /// Letter spacing in points, as designs specify it (negative = tighter).
    ///
    /// Not part of `font`, because SwiftUI applies tracking as a TEXT modifier
    /// rather than a font attribute — see `Text.applySDUIFont(_:)`, which is the
    /// only correct way to apply this pair together.
    var tracking: CGFloat?
    /// A font the app registered: set by the trigger host, or a sheet's app family for its skin role marker.
    var family: String?
    /// A sheet's hosted `asset:` face (amendment 5); drawn only once its gate built it, else the fallback face.
    var asset: SDUIAssetFontRef?

    /// The system font, or the custom face as `uiFont()` resolves it, so drawing and measuring
    /// share one face and a custom face never scales with Dynamic Type on its own.
    var font: Font {
        guard family != nil || asset != nil else { return .system(size: size, weight: weight.fontWeight) }
        return Font(uiFont())
    }

    /// The UIKit font with the same face, for metrics (SwiftUI exposes none). A custom family's
    /// nearest face to the weight; a one-face family draws that face at every weight. A hosted face
    /// draws as built once a gate published it, else the condensed system fallback.
    func uiFont(scale: CGFloat = 1) -> UIFont {
        let size = size * scale
        if let asset {
            if let sha = asset.sha256, let face = SDUIAssetFontRegistry.face(sha) { return UIFont(descriptor: face.descriptor, size: size) }
            return SDUIAssetFontRegistry.fallbackFont(size: size, weight: weight.uiFontWeight)
        }
        if let family, let descriptor = Self.customFace(family: family, weight: weight.uiFontWeight, monospacedDigits: monospacedDigits == true) {
            return UIFont(descriptor: descriptor, size: size)
        }
        return monospacedDigits == true
            ? .monospacedDigitSystemFont(ofSize: size, weight: weight.uiFontWeight)
            : .systemFont(ofSize: size, weight: weight.uiFontWeight)
    }

    private struct FaceKey: Hashable {
        let family: String
        let weight: CGFloat
        let monospacedDigits: Bool
    }

    private static let facesLock = NSLock()
    nonisolated(unsafe) private static var faces: [FaceKey: UIFontDescriptor?] = [:]

    /// The matched face, cached: scale groups measure many times per layout pass.
    private static func customFace(family: String, weight: UIFont.Weight, monospacedDigits: Bool) -> UIFontDescriptor? {
        let key = FaceKey(family: family, weight: weight.rawValue, monospacedDigits: monospacedDigits)
        facesLock.lock()
        defer { facesLock.unlock() }
        if let cached = faces[key] { return cached }
        var descriptor: UIFontDescriptor?
        if let named = UIFont(name: family, size: 17) {
            var attributes: [UIFontDescriptor.AttributeName: Any] = [
                .family: named.familyName, .traits: [UIFontDescriptor.TraitKey.weight: weight],
            ]
            // A variable face ignores the weight trait, so its wght axis carries the weight instead.
            if Self.hasWeightAxis(named) {
                attributes[UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String)] = [Self.wghtTag: Self.cssWeight(weight)]
            }
            if monospacedDigits, #available(iOS 15.0, *) {
                attributes[.featureSettings] = [[UIFontDescriptor.FeatureKey.type: kNumberSpacingType, .selector: kMonospacedNumbersSelector]]
            }
            descriptor = UIFontDescriptor(fontAttributes: attributes)
        }
        faces[key] = .some(descriptor)
        return descriptor
    }

    static let wghtTag = 0x77676874

    static func hasWeightAxis(_ font: UIFont) -> Bool {
        let axes = CTFontCopyVariationAxes(font as CTFont) as? [[CFString: Any]] ?? []
        return axes.contains { ($0[kCTFontVariationAxisIdentifierKey] as? Int) == wghtTag }
    }

    /// The CSS weight (100 to 900) nearest to a UIKit weight.
    static func cssWeight(_ weight: UIFont.Weight) -> Int {
        let scale: [(UIFont.Weight, Int)] = [(.ultraLight, 100), (.thin, 200), (.light, 300), (.regular, 400), (.medium, 500),
                                             (.semibold, 600), (.bold, 700), (.heavy, 800), (.black, 900)]
        return scale.min { abs($0.0.rawValue - weight.rawValue) < abs($1.0.rawValue - weight.rawValue) }?.1 ?? 400
    }
    
    static let title = SDUIFont(size: 24, weight: .semibold)
    static let subtitle = SDUIFont(size: 17, weight: .regular)
    static let body = SDUIFont(size: 16, weight: .regular)
    static let caption = SDUIFont(size: 15, weight: .semibold)
    static let small = SDUIFont(size: 12, weight: .bold)
}

// MARK: - Layout & Styling

enum SDUIAlignment: String, Decodable {
    case leading, trailing, center
    case top, bottom
    case topLeading, topTrailing
    case bottomLeading, bottomTrailing
    
    var horizontalAlignment: HorizontalAlignment {
        switch self {
        case .leading, .topLeading, .bottomLeading: return .leading
        case .trailing, .topTrailing, .bottomTrailing: return .trailing
        case .center, .top, .bottom: return .center
        }
    }
    
    var verticalAlignment: VerticalAlignment {
        switch self {
        case .top, .topLeading, .topTrailing: return .top
        case .bottom, .bottomLeading, .bottomTrailing: return .bottom
        case .center, .leading, .trailing: return .center
        }
    }
    
    var alignment: Alignment {
        switch self {
        case .leading: return .leading
        case .trailing: return .trailing
        case .center: return .center
        case .top: return .top
        case .bottom: return .bottom
        case .topLeading: return .topLeading
        case .topTrailing: return .topTrailing
        case .bottomLeading: return .bottomLeading
        case .bottomTrailing: return .bottomTrailing
        }
    }
    
    var textAlignment: TextAlignment {
        switch self {
        case .leading, .topLeading, .bottomLeading: return .leading
        case .trailing, .topTrailing, .bottomTrailing: return .trailing
        case .center, .top, .bottom: return .center
        }
    }
}

struct SDUIPadding: Decodable {
    var top: CGFloat?
    var leading: CGFloat?
    var bottom: CGFloat?
    var trailing: CGFloat?
    var horizontal: CGFloat?
    var vertical: CGFloat?
    var all: CGFloat?
    
    var edgeInsets: EdgeInsets {
        EdgeInsets(
            top: top ?? vertical ?? all ?? 0,
            leading: leading ?? horizontal ?? all ?? 0,
            bottom: bottom ?? vertical ?? all ?? 0,
            trailing: trailing ?? horizontal ?? all ?? 0
        )
    }
    
    static func all(_ value: CGFloat) -> SDUIPadding {
        SDUIPadding(all: value)
    }
    
    static func horizontal(_ value: CGFloat) -> SDUIPadding {
        SDUIPadding(horizontal: value)
    }
    
    static func vertical(_ value: CGFloat) -> SDUIPadding {
        SDUIPadding(vertical: value)
    }
    
    static func top(_ value: CGFloat) -> SDUIPadding {
        SDUIPadding(top: value)
    }
    
    static func leading(_ value: CGFloat) -> SDUIPadding {
        SDUIPadding(leading: value)
    }
    
    static func trailing(_ value: CGFloat) -> SDUIPadding {
        SDUIPadding(trailing: value)
    }
    
    static func bottom(_ value: CGFloat) -> SDUIPadding {
        SDUIPadding(bottom: value)
    }
}

/// Represents a dimension that can be a fixed value or infinity
enum SDUIDimension: Decodable {
    case fixed(CGFloat)
    case infinity
    
    var value: CGFloat? {
        switch self {
        case .fixed(let v): return v
        case .infinity: return .infinity
        }
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let stringValue = try? container.decode(String.self), stringValue == "infinity" {
            self = .infinity
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .fixed(CGFloat(doubleValue))
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected number or 'infinity'")
        }
    }
}

struct SDUIFrame: Decodable {
    var width: CGFloat?
    var height: CGFloat?
    var minWidth: CGFloat?
    var maxWidth: SDUIDimension?
    var minHeight: CGFloat?
    var maxHeight: SDUIDimension?
    var alignment: SDUIAlignment?
    
    // Computed properties for CGFloat values
    var maxWidthValue: CGFloat? { maxWidth?.value }
    var maxHeightValue: CGFloat? { maxHeight?.value }
    
    static func fixed(width: CGFloat, height: CGFloat) -> SDUIFrame {
        SDUIFrame(width: width, height: height)
    }
    
    static func width(_ width: CGFloat) -> SDUIFrame {
        SDUIFrame(width: width)
    }
    
    static func height(_ height: CGFloat) -> SDUIFrame {
        SDUIFrame(height: height)
    }
    
    static func maxWidth(_ maxWidth: CGFloat, alignment: SDUIAlignment? = nil) -> SDUIFrame {
        SDUIFrame(maxWidth: .fixed(maxWidth), alignment: alignment)
    }
    
    static var infinity: SDUIFrame {
        SDUIFrame(maxWidth: .infinity)
    }
    
    static func infinityWidth(alignment: SDUIAlignment) -> SDUIFrame {
        SDUIFrame(maxWidth: .infinity, alignment: alignment)
    }
    
    static func infinityBoth(alignment: SDUIAlignment) -> SDUIFrame {
        SDUIFrame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
    }
}

struct SDUIShadow: Decodable {
    let color: SDUIColor
    let radius: CGFloat
    let x: CGFloat
    let y: CGFloat
    let opacity: CGFloat?
    
    init(color: SDUIColor, radius: CGFloat, x: CGFloat, y: CGFloat, opacity: CGFloat? = nil) {
        self.color = color
        self.radius = radius
        self.x = x
        self.y = y
        self.opacity = opacity
    }
    
    static func standard(opacity: CGFloat = 0.1) -> SDUIShadow {
        SDUIShadow(color: .semantic(.label), radius: 4, x: 0, y: 0, opacity: opacity)
    }
}

/// An INSET (inner) shadow — SwiftUI has no native one. Mirrors `SDUIShadow`'s
/// shape (color/x/y/opacity) but the blur falls INSIDE the element's shape and
/// is clipped to its corner radius, so it reads as an inner glow/recess on the
/// edges. Accepts either `radius` or `blur` for the blur amount. The color
/// supports the full `SDUIColor` union (e.g. `{"binding":"offerDominantColor"}`
/// + `opacity`), exactly like other colors.
///
/// Example (Figma `-8px 1px 13px 0 rgba(...,0.13) inset`):
/// `{ "color": {"binding":"offerDominantColor","opacity":0.13}, "x": -8, "y": 1, "blur": 13 }`
struct SDUIInnerShadow: Decodable {
    let color: SDUIColor
    let x: CGFloat
    let y: CGFloat
    /// Blur radius. JSON may use `radius` or `blur` (alias).
    let radius: CGFloat
    /// Extra opacity multiplier applied to the resolved color (matches
    /// `SDUIShadow.opacity`). Optional; defaults to 1.0 when omitted so a color
    /// that already encodes its own alpha/opacity renders as-authored.
    let opacity: CGFloat?

    private enum CodingKeys: String, CodingKey {
        case color, x, y, radius, blur, opacity
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.color = try c.decode(SDUIColor.self, forKey: .color)
        self.x = (try c.decodeIfPresent(CGFloat.self, forKey: .x)) ?? 0
        self.y = (try c.decodeIfPresent(CGFloat.self, forKey: .y)) ?? 0
        let radiusValue = try c.decodeIfPresent(CGFloat.self, forKey: .radius)
        let blurValue = try c.decodeIfPresent(CGFloat.self, forKey: .blur)
        self.radius = radiusValue ?? blurValue ?? 0
        self.opacity = try c.decodeIfPresent(CGFloat.self, forKey: .opacity)
    }

    init(color: SDUIColor, x: CGFloat, y: CGFloat, radius: CGFloat, opacity: CGFloat? = nil) {
        self.color = color
        self.x = x
        self.y = y
        self.radius = radius
        self.opacity = opacity
    }
}

enum SDUIClipShape: Decodable {
    case rectangle(cornerRadius: CGFloat)
    case circle
    case capsule
    
    private enum CodingKeys: String, CodingKey {
        case rectangle, circle, capsule
    }
    
    private struct RectangleData: Decodable {
        let cornerRadius: CGFloat
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let data = try? container.decode(RectangleData.self, forKey: .rectangle) {
            self = .rectangle(cornerRadius: data.cornerRadius)
        } else if container.contains(.circle) {
            self = .circle
        } else if container.contains(.capsule) {
            self = .capsule
        } else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown clip shape"))
        }
    }
}

/// Per-corner radius configuration for uneven rounded rectangles
struct SDUICornerRadii: Decodable {
    var topLeading: CGFloat?
    var topTrailing: CGFloat?
    var bottomLeading: CGFloat?
    var bottomTrailing: CGFloat?
    
    /// Returns RectangleCornerRadii for use with UnevenRoundedRectangle
    @available(iOS 16.0, *)
    var rectCornerRadii: RectangleCornerRadii {
        RectangleCornerRadii(
            topLeading: topLeading ?? 0,
            bottomLeading: bottomLeading ?? 0,
            bottomTrailing: bottomTrailing ?? 0,
            topTrailing: topTrailing ?? 0
        )
    }
}

/// The transform an element takes in ONE state of the state machine.
///
/// Only the four transform fields, deliberately. A state change animates
/// position and appearance; it does not re-layout. Interpolating a frame or a
/// corner radius across a transition is a different, much larger promise.
struct SDUIStateStyle: Decodable {
    var offset: SDUIOffset?
    var scale: CGFloat?
    var rotation: CGFloat?
    var opacity: CGFloat?
    /// A 3D turn of the pose (Phase 0): the 360° card flip in 2D.
    var rotation3D: SDUIRotation3D?
}

/// Degrees about each axis, applied Y, then X, then Z, with a perspective (0 = flat, 1 = SwiftUI's default).
struct SDUIRotation3D: Decodable, Equatable {
    var x: Double?
    var y: Double?
    var z: Double?
    var perspective: Double?
    /// What shows while the element faces away (§20.1): `hidden` (the default) draws nothing, `visible`
    /// draws the mirrored content. Ignored when `back` is set.
    var backface: SDUIBackface?
    /// An element drawn as the back face while the element faces away (§20.1).
    var back: SDUIElement?

    enum CodingKeys: String, CodingKey { case x, y, z, perspective, backface, back }

    init(x: Double? = nil, y: Double? = nil, z: Double? = nil, perspective: Double? = nil,
         backface: SDUIBackface? = nil, back: SDUIElement? = nil) {
        self.x = x
        self.y = y
        self.z = z
        self.perspective = perspective
        self.backface = backface
        self.back = back
    }

    /// The angles decode strictly, as before; `backface` and `back` are Phase 0 keys, so a value this SDK
    /// can't read is dropped rather than failing the style.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        x = try c.decodeIfPresent(Double.self, forKey: .x)
        y = try c.decodeIfPresent(Double.self, forKey: .y)
        z = try c.decodeIfPresent(Double.self, forKey: .z)
        perspective = try c.decodeIfPresent(Double.self, forKey: .perspective)
        backface = try? c.decodeIfPresent(SDUIBackface.self, forKey: .backface)
        back = try? c.decodeIfPresent(SDUIElement.self, forKey: .back)
    }

    /// `back` is compared by presence: elements have no equality, and only the angles animate.
    static func == (lhs: SDUIRotation3D, rhs: SDUIRotation3D) -> Bool {
        lhs.x == rhs.x && lhs.y == rhs.y && lhs.z == rhs.z && lhs.perspective == rhs.perspective
            && lhs.backface == rhs.backface && (lhs.back == nil) == (rhs.back == nil)
    }
}

enum SDUIBackface: String, Decodable {
    case hidden
    case visible
}

/// How a state transition interpolates. Server-driven, so a designer can
/// retime the gift box opening without a release.
enum SDUIAnimationCurve: String, Decodable {
    case linear
    case easeIn
    case easeOut
    case easeInOut
    /// Overshoots and settles. The lid leaving the box wants this.
    case spring
}

struct SDUIAnimationSpec: Decodable {
    var curve: SDUIAnimationCurve?
    /// A shared motion token (`enter`, `exit`, `emphasis`, `micro`), preferred over `curve` when this SDK
    /// knows it. A new key, not new `curve` values: older SDKs fail on an unknown enum value but ignore keys.
    var curveToken: String?
    /// Seconds to wait before the state change animates (Phase 0, 0...2), so a payoff can sequence its
    /// flip, then its stamp, then its value. Older SDKs ignore the key.
    var delay: Double?

    var resolvedDelay: Double { min(max(delay ?? 0, 0), 2) }
    /// Seconds for the timing curves. A `spring` takes it as its RESPONSE, the
    /// time to approach the target before it overshoots and settles, so it still
    /// controls the pace rather than being ignored.
    var duration: Double?

    /// Clamped, because a negative duration is a SwiftUI precondition failure
    /// and an absurd one stalls the sheet on a half-open box.
    var resolvedDuration: Double { min(max(duration ?? 0.35, 0), 10) }

    /// The spring's response, floored.
    ///
    /// A response of 0 is SwiftUI's infinitely stiff spring, which snaps, so
    /// `duration: 0` would silently turn a spring into a cut.
    var resolvedSpringResponse: Double {
        min(max(duration ?? 0.35, Self.minimumSpringResponse), 10)
    }

    /// Below this a spring reads as a cut. Mirrors Android's floor.
    static let minimumSpringResponse: Double = 0.05
}

/// Holds a large optional style group on the heap, so an inline `SDUIStyle` stays small enough for Debug decode frames off main.
@propertyWrapper
struct SDUIBoxed<Value> {
    private final class Box { let value: Value; init(_ value: Value) { self.value = value } }
    private var box: Box
    init(wrappedValue: Value) { box = Box(wrappedValue) }
    var wrappedValue: Value {
        get { box.value }
        set { box = Box(newValue) }
    }
}

extension SDUIBoxed: Decodable where Value: Decodable {
    init(from decoder: Decoder) throws { self.init(wrappedValue: try Value(from: decoder)) }
}

/// An optional held behind one nil-able reference: a value allocates a box, nil allocates nothing.
/// For rarely served fields, so every view that copies a style or text copies one pointer instead.
@propertyWrapper
struct SDUIOptionalBox<Wrapped> {
    private final class Box { let value: Wrapped; init(_ value: Wrapped) { self.value = value } }
    private var box: Box?
    init(wrappedValue: Wrapped?) { box = wrappedValue.map(Box.init) }
    var wrappedValue: Wrapped? {
        get { box?.value }
        set { box = newValue.map(Box.init) }
    }
    /// Whether a box is allocated (tests).
    var isAllocated: Bool { box != nil }
    var projectedValue: SDUIOptionalBox<Wrapped> { self }
}

extension SDUIOptionalBox: Decodable where Wrapped: Decodable {
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        self.init(wrappedValue: c.decodeNil() ? nil : try c.decode(Wrapped.self))
    }
}

extension KeyedDecodingContainer {
    /// Missing or null decodes to nil, as the plain optional did. Generic, so it skips a type's own
    /// `decodeIfPresent` overload: box only types that have none (`SDUIBoxed` is for those).
    func decode<T: Decodable>(_: SDUIOptionalBox<T>.Type, forKey key: Key) throws -> SDUIOptionalBox<T> {
        SDUIOptionalBox(wrappedValue: try decodeIfPresent(T.self, forKey: key))
    }
}

extension KeyedDecodingContainer {
    // One overload per boxed type, so each still reaches its own `decodeIfPresent` (the sheet motion checks live there).
    func decode(_: SDUIBoxed<SDUIPadding?>.Type, forKey key: Key) throws -> SDUIBoxed<SDUIPadding?> {
        SDUIBoxed(wrappedValue: try decodeIfPresent(SDUIPadding.self, forKey: key))
    }
    func decode(_: SDUIBoxed<SDUIFrame?>.Type, forKey key: Key) throws -> SDUIBoxed<SDUIFrame?> {
        SDUIBoxed(wrappedValue: try decodeIfPresent(SDUIFrame.self, forKey: key))
    }
    func decode(_: SDUIBoxed<SDUIShadow?>.Type, forKey key: Key) throws -> SDUIBoxed<SDUIShadow?> {
        SDUIBoxed(wrappedValue: try decodeIfPresent(SDUIShadow.self, forKey: key))
    }
    func decode(_: SDUIBoxed<SDUIInnerShadow?>.Type, forKey key: Key) throws -> SDUIBoxed<SDUIInnerShadow?> {
        SDUIBoxed(wrappedValue: try decodeIfPresent(SDUIInnerShadow.self, forKey: key))
    }
    func decode(_: SDUIBoxed<SDUILoop?>.Type, forKey key: Key) throws -> SDUIBoxed<SDUILoop?> {
        SDUIBoxed(wrappedValue: try decodeIfPresent(SDUILoop.self, forKey: key))
    }
    func decode(_: SDUIBoxed<SDUIEnter?>.Type, forKey key: Key) throws -> SDUIBoxed<SDUIEnter?> {
        SDUIBoxed(wrappedValue: try decodeIfPresent(SDUIEnter.self, forKey: key))
    }
    func decode(_: SDUIBoxed<SDUIElementAnimationSpec?>.Type, forKey key: Key) throws -> SDUIBoxed<SDUIElementAnimationSpec?> {
        SDUIBoxed(wrappedValue: try decodeIfPresent(SDUIElementAnimationSpec.self, forKey: key))
    }
    func decode(_: SDUIBoxed<SDUIExit?>.Type, forKey key: Key) throws -> SDUIBoxed<SDUIExit?> {
        SDUIBoxed(wrappedValue: try decodeIfPresent(SDUIExit.self, forKey: key))
    }
    func decode(_: SDUIBoxed<SDUITimedAction?>.Type, forKey key: Key) throws -> SDUIBoxed<SDUITimedAction?> {
        SDUIBoxed(wrappedValue: try decodeIfPresent(SDUITimedAction.self, forKey: key))
    }
}

/// Complete styling for any element
struct SDUIStyle: Decodable {
    @SDUIBoxed var padding: SDUIPadding? = nil
    @SDUIBoxed var frame: SDUIFrame? = nil
    var cornerRadius: CGFloat?
    /// Per-corner radius (takes precedence over cornerRadius if specified)
    var cornerRadii: SDUICornerRadii?
    var backgroundColor: SDUIColor?
    @SDUIBoxed var shadow: SDUIShadow? = nil
    /// Inset (inner) shadow — glow/recess clipped inside the element's shape.
    @SDUIBoxed var innerShadow: SDUIInnerShadow? = nil
    var opacity: CGFloat?
    var clipShape: SDUIClipShape?
    var clipped: Bool?
    var ignoresSafeArea: Bool?
    var layoutPriority: Double?
    /// Makes the view fill the container width (like containerRelativeFrame(.horizontal))
    var containerRelativeFrame: SDUIContainerRelativeFrame?
    /// For scroll views - uses scrollTargetLayout
    var scrollTargetLayout: Bool?
    /// Border width in points
    var borderWidth: CGFloat?
    /// Border color
    var borderColor: SDUIColor?
    /// Shrink-wraps content along the given axes, overriding any parent
    /// proposal along that axis. Use `{ "vertical": true }` on a parent stack
    /// so it matches its tallest child's intrinsic height even when the
    /// enclosing scroll view would otherwise propose infinite space.
    var fixedSize: SDUIFixedSize?

    // MARK: - Generic transforms (additive, optional)

    /// Translates the element by `{x, y}` points after layout.
    var offset: SDUIOffset?
    /// Per-state transforms, keyed by state name.
    ///
    /// This is what makes a state change ANIMATE rather than cut. A
    /// `conditional` on `stateEquals` can already vary an offset per state, but
    /// it swaps view identity, so SwiftUI dissolves one subtree into another
    /// instead of moving a lid. One element carrying a per-state style keeps
    /// its identity across the transition, which is the whole point.
    ///
    /// A state this map does not name falls back to the base style, so the
    /// closed box is authored once in the ordinary fields.
    var stateStyles: [String: SDUIStateStyle]?
    /// A repeating animation; it holds its pose while paused (off screen, covered, backgrounded) and reduce motion stills it.
    @SDUIBoxed var loop: SDUILoop? = nil
    /// Sheets only: an entrance played once when the element appears.
    @SDUIBoxed var enter: SDUIEnter? = nil
    /// Sheets only: the element's Lottie `animation`, set by the element decoder, never read from `style`.
    @SDUIBoxed var animation: SDUIElementAnimationSpec? = nil
    /// Sheets only: an exit played when a `setState` removes the element's branch.
    @SDUIBoxed var exit: SDUIExit? = nil
    /// Sheets only: the element's `after`, set by the element decoder, never read from `style`.
    @SDUIBoxed var after: SDUITimedAction? = nil
    /// Sheets only: the element's `persistKey`, set by the element decoder, never read from `style`.
    var persistKey: SDUIPersistKey?
    /// Forces the subtree's layout direction (a clock reads left to right in every language).
    var layoutDirection: SDUILayoutDirection?
    /// Hides the element from accessibility (decorative icons and logos).
    var accessibilityHidden: Bool?
    /// How to interpolate between those states. Absent means a hard cut, which
    /// is what every shipped variant does today.
    /// Boxed: it grew Phase 0's `delay` and `curveToken`, and few styles carry it.
    @SDUIOptionalBox var stateAnimation: SDUIAnimationSpec? = nil
    /// Uniform scale factor (1.0 = normal). Applied after frame.
    var scale: CGFloat?
    /// Rotation in degrees, clockwise. Applied after frame.
    var rotation: CGFloat?
    /// A 3D turn (Phase 0); usually set per state in `stateStyles`.
    @SDUIOptionalBox var rotation3D: SDUIRotation3D? = nil
    /// Fraction (0...1) of the container's width to occupy, via
    /// `containerRelativeFrame(.horizontal) { width, _ in width * fraction }`.
    /// Enables exact fractional sizing (e.g. an anchor card at 0.70).
    var relativeWidth: CGFloat?
    /// Fraction (0...1) of the container's height to occupy.
    var relativeHeight: CGFloat?
    /// An element layered ABOVE the content (e.g. a badge, a sheen).
    var overlay: SDUIElement?
    /// An element layered BEHIND the content (e.g. a tinted card background).
    var backgroundElement: SDUIElement?
    /// Gradient stroke around the element.
    var gradientBorder: SDUIGradientBorder?

    /// Scroll-driven transform: interpolates rotation/scale/opacity based on
    /// the element's position in an enclosing scrollView. The listed values
    /// are applied at the off-center extremes (leading/trailing edges) and
    /// animate to identity (0°, 1.0, 1.0) as the element reaches the center.
    /// Use on carousel cards so side cards appear rotated/smaller/faded and
    /// smoothly settle as they slide to center. No-op outside a scrollView.
    var scrollTransition: SDUIScrollTransition?

    /// Scroll-driven opacity: maps centered → `centeredOpacity` (default 1) and
    /// off-center → `offCenterOpacity` (default 0). Layer a colored face above a
    /// white face with `scrollFade` on the colored face to crossfade the brand
    /// fill in as a card centers — a smooth alternative to a binary swap.
    var scrollFade: SDUIScrollFade?

    /// Insets THIS element by the device safe area via SwiftUI
    /// `.safeAreaPadding(...)`. The data-driven primitive for "this element
    /// respects the safe area" — put it on the content vStack so it clears the
    /// Dynamic Island / home indicator while a sibling full-bleed background
    /// fills behind it. Accepts `true` (= all edges) or an edges object
    /// `{ "top": true, "bottom": true, "leading": true, "trailing": true }`.
    var safeAreaPadding: SDUISafeAreaPadding?

    static let none = SDUIStyle()

    /// This style as it applies in `state`.
    ///
    /// Only the four transform fields are overridden, and only the ones the
    /// state actually names: everything else, including a transform the state
    /// leaves out, keeps the base value. That holds per AXIS inside `offset`
    /// too, so a state that moves a lid vertically keeps its authored `x`. So the closed box is authored once in
    /// the ordinary fields and each state says only what moves.
    ///
    /// Returns self unchanged when there is no map or no entry for `state`,
    /// which is every variant shipped today.
    func resolved(forState state: String) -> SDUIStyle {
        guard let override = stateStyles?[state] else { return self }
        var copy = self
        // Per AXIS, not per object. `x` and `y` are separately optional, so
        // replacing the whole offset dropped the axis the state left out to
        // zero and interpolated toward that.
        if let offset = override.offset {
            copy.offset = SDUIOffset(x: offset.x ?? copy.offset?.x,
                                     y: offset.y ?? copy.offset?.y)
        }
        if let scale = override.scale { copy.scale = scale }
        if let rotation = override.rotation { copy.rotation = rotation }
        if let opacity = override.opacity { copy.opacity = opacity }
        // Per field, as `offset` is: a state that names only `y` keeps the base's back, backface and perspective
        // (round 6 P2-3).
        if let rotation3D = override.rotation3D {
            let base = copy.rotation3D
            copy.rotation3D = SDUIRotation3D(
                x: rotation3D.x ?? base?.x, y: rotation3D.y ?? base?.y, z: rotation3D.z ?? base?.z,
                perspective: rotation3D.perspective ?? base?.perspective,
                backface: rotation3D.backface ?? base?.backface, back: rotation3D.back ?? base?.back)
        }
        return copy
    }

    /// Whether this element takes part in state transitions at all.
    var animatesStateChange: Bool { stateStyles?.isEmpty == false }

    /// Whether the element opts into Phase 0 motion: a `rotation3D` anywhere, or a `stateAnimation`
    /// with `delay` or `curveToken`. Only such elements leave origin/main's state-animation path.
    var usesPhase0Motion: Bool {
        usesRotation3D || stateAnimation?.delay != nil || stateAnimation?.curveToken != nil
    }

    /// Whether the base style or any state names `rotation3D`.
    var usesRotation3D: Bool {
        rotation3D != nil || (stateStyles?.values.contains { $0.rotation3D != nil } ?? false)
    }

    /// Best-effort corner radius for the element, resolved from `cornerRadius`,
    /// `cornerRadii` (max corner), or a rectangle `clipShape`. Used to clip the
    /// inner shadow so its glow follows the element's rounding. 0 = square.
    var resolvedCornerRadius: CGFloat {
        if let cornerRadius { return cornerRadius }
        if let r = cornerRadii {
            return max(r.topLeading ?? 0, r.topTrailing ?? 0, r.bottomLeading ?? 0, r.bottomTrailing ?? 0)
        }
        if let clip = clipShape, case .rectangle(let r) = clip { return r }
        return 0
    }
}

/// Per-element safe-area inset config. Decodes from `true` (all edges) or an
/// edges object selecting individual edges. The data-driven counterpart to the
/// root-bleed policy: the root bleeds (full-bleed background), this opts an
/// element back into the safe area.
struct SDUISafeAreaPadding: Decodable {
    var top: Bool?
    var bottom: Bool?
    var leading: Bool?
    var trailing: Bool?

    /// The SwiftUI `Edge.Set` to inset. `true` → `.all`; otherwise the union of
    /// the individually-selected edges.
    var edges: Edge.Set {
        if isAll { return .all }
        var set: Edge.Set = []
        if top == true { set.insert(.top) }
        if bottom == true { set.insert(.bottom) }
        if leading == true { set.insert(.leading) }
        if trailing == true { set.insert(.trailing) }
        return set
    }

    /// True when decoded from the `true` shorthand (all edges).
    private var isAll: Bool = false

    private enum CodingKeys: String, CodingKey {
        case top, bottom, leading, trailing
    }

    init(from decoder: Decoder) throws {
        // Shorthand: `"safeAreaPadding": true` → all edges. `false` → none.
        if let single = try? decoder.singleValueContainer(),
           let flag = try? single.decode(Bool.self) {
            self.isAll = flag
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.top = try container.decodeIfPresent(Bool.self, forKey: .top)
        self.bottom = try container.decodeIfPresent(Bool.self, forKey: .bottom)
        self.leading = try container.decodeIfPresent(Bool.self, forKey: .leading)
        self.trailing = try container.decodeIfPresent(Bool.self, forKey: .trailing)
    }

    /// Memberwise init for tests / programmatic construction.
    init(top: Bool? = nil, bottom: Bool? = nil, leading: Bool? = nil, trailing: Bool? = nil, all: Bool = false) {
        self.top = top
        self.bottom = bottom
        self.leading = leading
        self.trailing = trailing
        self.isAll = all
    }
}

/// Scroll-driven transform applied via SwiftUI `.scrollTransition`. Values are
/// the off-center extremes; the element interpolates to identity at center.
struct SDUIScrollTransition: Decodable {
    /// Degrees of rotation at the off-center extreme (interpolates to 0).
    var rotation: CGFloat?
    /// Scale at the off-center extreme (interpolates to 1.0).
    var scale: CGFloat?
    /// Opacity at the off-center extreme (interpolates to 1.0).
    var opacity: CGFloat?
    /// Vertical offset (points) at the off-center extreme (interpolates to 0).
    var yOffset: CGFloat?
}

/// Scroll-driven opacity crossfade. `centeredOpacity` when the element is
/// centered in the scrollView, `offCenterOpacity` at the extremes.
struct SDUIScrollFade: Decodable {
    var centeredOpacity: CGFloat?
    var offCenterOpacity: CGFloat?
}

/// `{x, y}` translation in points.
struct SDUIOffset: Decodable {
    var x: CGFloat?
    var y: CGFloat?
}

/// Gradient stroke configuration. Stops accept the full `SDUIColor` union
/// (hex / semantic / appearance / binding + transforms).
struct SDUIGradientBorder: Decodable {
    let colors: [SDUIColor]
    var width: CGFloat?
    /// Direction of the gradient sweep. Default: leadingToTrailing.
    var direction: SDUIGradientDirection?
    /// Corner radius the stroke follows. Falls back to the style's
    /// `cornerRadius` when omitted.
    var cornerRadius: CGFloat?
}

struct SDUIFixedSize: Decodable {
    var horizontal: Bool?
    var vertical: Bool?
}

/// Configuration for containerRelativeFrame behavior
struct SDUIContainerRelativeFrame: Decodable {
    var axis: SDUIScrollAxis?
    
    static let horizontal = SDUIContainerRelativeFrame(axis: .horizontal)
    static let vertical = SDUIContainerRelativeFrame(axis: .vertical)
}

// MARK: - Scroll Axis (needed by SDUIContainerRelativeFrame)

enum SDUIScrollAxis: String, Decodable {
    case horizontal, vertical
    
    var axis: Axis.Set {
        switch self {
        case .horizontal: return .horizontal
        case .vertical: return .vertical
        }
    }
}
