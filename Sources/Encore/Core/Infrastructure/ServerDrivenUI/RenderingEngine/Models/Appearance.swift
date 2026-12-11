// Colour tokens for SDUI variants: variant JSON names a role (`.accent`, `.background`) instead of a hex,
// so one variant renders in each app's brand. Resolution rules: docs/architecture/appearance.md.

import SwiftUI

// MARK: - Appearance Color Tokens

/// Encore theme tokens (Apple semantics are `SDUISemanticColor`), filled from the placement's `AppearanceConfig`
/// and the server's accents. A stable contract: renaming a case breaks every shipped variant that names it.
enum SDUIAppearanceColor: String, Decodable {
    /// Primary brand colour for CTAs and selected states: placement `accentColor`, else the server accent.
    case accent

    /// Text and icons on `.accent`: `onAccentColor` with a code accent, else black or white on it, else white.
    case onAccent

    /// Secondary accent used for title highlights — e.g. the "for free" run
    /// in a segmented heading. Sourced from `RemoteConfig.accentTitleColor`.
    case accentTitle

    /// Root background of the sheet / screen. Default: system grouped background.
    case background

    /// Foreground color (text, icons) that sits on top of `.background`.
    /// Default: primary label.
    case onBackground

    /// Elevated surface — cards, rows, modals inside the background. Default:
    /// system background.
    case surface

    /// Foreground color that sits on top of `.surface`. Default: primary label.
    case onSurface

    /// Stroke/divider color. Default: separator.
    case border

    /// De-emphasized text/icon color for secondary copy, disabled states,
    /// helper text. Default: secondary label.
    case muted

    /// Ink for content on an accent fill (trigger mounts only): the trigger's background colour
    /// when it reads on the accent, else black or white. A sheet using it fails to decode.
    case inkOnAccent

    /// Secondary copy (trigger mounts only): the publisher's secondary text colour, else the text colour.
    case secondary

    /// Progress tracks (trigger mounts only): the publisher's track colour, else the text colour.
    case track

    /// A background gradient's second stop (trigger mounts only): the publisher's
    /// `backgroundEndColor`, else the background, so a card is solid unless the placement sets it.
    case backgroundEnd

    /// Tokens that exist only in trigger mounts; a sheet using one fails to decode.
    static let triggerOnly: Set<SDUIAppearanceColor> = [.inkOnAccent, .secondary, .track, .backgroundEnd]

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        // Trigger-only tokens fail like any unknown token outside a trigger mount.
        guard let token = SDUIAppearanceColor(rawValue: raw),
              !Self.triggerOnly.contains(token) || decoder.isTriggerMount else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown appearance token \(raw)"))
        }
        self = token
    }

    /// Destructive/error color. Default: system red.
    case error
}

// MARK: - Appearance

/// Resolved once per presentation in `SDUIContext` (placement overrides, server accents, defaults)
/// and injected via `\.sduiAppearance` for `ViewModifier`s.
///
/// A reference type with identity equality: SwiftUI can then skip dependent
/// modifiers when the same presentation's appearance is re-injected, instead
/// of invalidating every `sduiAppearance` reader on each render (an iOS 17
/// layout-loop trigger). Every property is an immutable `Sendable` value.
final class Appearance: Equatable, Sendable {
    let accent: Color
    let onAccent: Color
    let accentTitle: Color
    let background: Color
    let onBackground: Color
    let surface: Color
    let onSurface: Color
    let border: Color
    let muted: Color
    let error: Color
    /// True when a publisher background is set, so system colours resolve onto tokens.
    let themesSemantics: Bool
    /// Set only by a trigger mount (`inkOnAccent` decodes nowhere else).
    let inkOnAccent: Color?
    /// The publisher's own secondary text and track colours (trigger mounts only). Unset, the
    /// tokens fall back to `onBackground`, faded by the node's opacity.
    let secondary: Color?
    let track: Color?
    /// The publisher's `backgroundEndColor` (trigger mounts only); unset, `backgroundEnd` is the background.
    let backgroundEnd: Color?
    /// Text drawn in `.accent` (a highlight, a text colour): an opaque code accent under 2:1 on the background,
    /// shaded to read 3:1. Nil for any other accent, which text then takes as it is.
    let accentText: Color?

    static func == (lhs: Appearance, rhs: Appearance) -> Bool {
        lhs === rhs
    }

    /// Whether `token` is a colour the publisher set, which a node's opacity never fades.
    func isPublisherSet(_ token: SDUIAppearanceColor) -> Bool {
        switch token {
        case .secondary: return secondary != nil
        case .track: return track != nil
        case .backgroundEnd: return backgroundEnd != nil
        default: return false
        }
    }

    /// Lookup — the *only* place the enum-to-stored-property mapping lives.
    /// Adding a token = add a case here.
    func color(for token: SDUIAppearanceColor) -> Color {
        switch token {
        case .accent:       return accent
        case .onAccent:     return onAccent
        case .accentTitle:  return accentTitle
        case .background:   return background
        case .onBackground: return onBackground
        case .surface:      return surface
        case .onSurface:    return onSurface
        case .border:       return border
        case .muted:        return muted
        case .error:        return error
        case .inkOnAccent:  return inkOnAccent ?? onAccent
        case .secondary:    return secondary ?? onBackground
        case .track:        return track ?? onBackground
        case .backgroundEnd: return backgroundEnd ?? background
        }
    }

    /// The palette with nothing from the server or the app, and the per-token fallback: Encore purple accent.
    static let `default` = Appearance(
        accent:       Color(hex: "#6743F5"),
        onAccent:     .white,
        accentTitle:  Color(hex: "#16BD25"),
        background:   Color(UIColor.systemGroupedBackground),
        onBackground: Color(UIColor.label),
        surface:      Color(UIColor.secondarySystemGroupedBackground),
        onSurface:    Color(UIColor.label),
        border:       Color(UIColor.separator),
        muted:        Color(UIColor.secondaryLabel),
        error:        Color(UIColor.systemRed)
    )

    /// Builds the session appearance: placement overrides, then server accents, then defaults.
    init(from uiValues: UIValues?, overrides: AppearanceConfig? = nil) {
        let fallback = Appearance.default
        let serverAccent = uiValues?.accentColor.flatMap { Color(hex: $0) }
        let accentOverride = AppearanceHex.parseField(overrides?.accentColor, name: "accentColor")
        self.accent = accentOverride?.color ?? serverAccent ?? fallback.accent
        // An accent from code gets ink that reads on it: the app's own, else black or white by contrast
        // (white on a translucent one, whose drawn colour depends on what is under it). Ink alone is ignored:
        // it was picked for that accent, not for the portal's or the default one.
        if let accentOverride {
            self.onAccent = AppearanceHex.parseField(overrides?.onAccentColor, name: "onAccentColor")?.color
                ?? (accentOverride.a == 255 ? accentOverride.contrastingInk.color : fallback.onAccent)
        } else {
            self.onAccent = fallback.onAccent
        }
        self.accentTitle = uiValues?.accentTitleColor.flatMap { Color(hex: $0) } ?? fallback.accentTitle
        self.error = fallback.error
        self.inkOnAccent = nil
        self.secondary = nil
        self.track = nil
        self.backgroundEnd = nil
        let backgroundOverride = AppearanceHex.parseField(overrides?.backgroundColor, name: "backgroundColor")
        let accentText = accentOverride.flatMap { Self.accentText($0, on: backgroundOverride) }

        // Web derives surface/border/muted from background + text (web-sdk styles.ts).
        guard let background = backgroundOverride else {
            self.background = fallback.background
            self.onBackground = fallback.onBackground
            self.surface = fallback.surface
            self.onSurface = fallback.onSurface
            self.border = fallback.border
            self.muted = fallback.muted
            self.themesSemantics = false
            self.accentText = accentText
            return
        }
        let textOverride = AppearanceHex.parseField(overrides?.textColor, name: "textColor")
        let text = textOverride ?? background.contrastingInk
        let backgroundColor = background.color
        let textColor = text.color
        self.background = backgroundColor
        self.onBackground = textColor
        self.onSurface = textColor
        self.muted = textColor.opacity(0.6)
        let surface = Self.surfaceOverride(overrides?.surfaceColor, on: background, textIsTheApps: textOverride != nil)
        self.surface = surface?.color ?? backgroundColor.sduiMixed(with: textColor, amount: 0.05)
        if let surface, let accentOverride, let shaded = Self.cardAccentText(accentOverride, on: background, surface: surface) {
            self.accentText = shaded
        } else {
            self.accentText = accentText
        }
        self.border = backgroundColor.sduiMixed(with: textColor, amount: 0.10)
        self.themesSemantics = true
    }

    /// The default canvas, `systemGroupedBackground`: light, dark, and dark on an elevated sheet.
    static let canvas = (
        light: AppearanceHex.RGBA(r: 0xF2, g: 0xF2, b: 0xF7, a: 255),
        dark: AppearanceHex.RGBA(r: 0, g: 0, b: 0, a: 255),
        darkElevated: AppearanceHex.RGBA(r: 0x1C, g: 0x1C, b: 0x1E, a: 255)
    )

    /// The app's card colour, or nil to derive it. Without a `textColor` the text is black or white for the
    /// background, so a card that would take the other ink (as drawn over the background) is ignored with one
    /// warning: its text would not read. With a `textColor`, the app's pair is used as given.
    private static func surfaceOverride(
        _ value: String?, on background: AppearanceHex.RGBA, textIsTheApps: Bool
    ) -> AppearanceHex.RGBA? {
        guard let value, let surface = AppearanceHex.parseField(value, name: "surfaceColor") else { return nil }
        if textIsTheApps || surface.over(background).contrastingInk == background.contrastingInk { return surface }
        Logger.warn(.presentation, "[APPEARANCE] Ignoring surfaceColor \"\(value.prefix(32))\": text derived from backgroundColor does not read on it; set textColor")
        return nil
    }

    /// Text in the accent also reads on the cards, when they sit on the same side of the 0.179 split as an opaque
    /// background: shading further toward that ink only raises its contrast with the background too.
    private static func cardAccentText(
        _ accent: AppearanceHex.RGBA, on background: AppearanceHex.RGBA, surface: AppearanceHex.RGBA
    ) -> Color? {
        guard accent.a == 255, background.a == 255 else { return nil }
        let drawn = surface.over(background)
        guard drawn.contrastingInk == background.contrastingInk else { return nil }
        return accent.readable(on: background).readable(on: drawn).color
    }

    private static func accentText(_ accent: AppearanceHex.RGBA, on background: AppearanceHex.RGBA?) -> Color? {
        guard accent.a == 255 else { return nil }
        if let background, background.a == 255 { return accent.readable(on: background).color }
        return Color(accentTextOnCanvas(accent))
    }

    /// `accent` readable on the default canvas, resolved with the traits `systemGroupedBackground` resolves with.
    static func accentTextOnCanvas(_ accent: AppearanceHex.RGBA) -> UIColor {
        let light = UIColor(accent.readable(on: canvas.light).color), dark = UIColor(accent.readable(on: canvas.dark).color)
        let darkElevated = UIColor(accent.readable(on: canvas.darkElevated).color)
        return UIColor { traits in
            guard traits.userInterfaceStyle == .dark else { return light }
            return traits.userInterfaceLevel == .elevated ? darkElevated : dark
        }
    }

    /// Apple semantic colour, mapped onto a token when `themesSemantics` is on.
    func semanticColor(_ semantic: SDUISemanticColor) -> Color {
        guard themesSemantics else { return semantic.color }
        switch semantic {
        case .systemGroupedBackground: return background
        case .systemBackground, .secondarySystemBackground, .secondarySystemGroupedBackground: return surface
        case .label: return onBackground
        case .secondaryLabel, .tertiaryLabel: return muted
        case .separator, .tertiarySystemFill: return border
        }
    }

    /// Explicit memberwise initializer used by `.default`, trigger mounts and tests.
    /// The trigger-only tokens are parameters because an instance is never mutated.
    init(
        accent: Color,
        onAccent: Color,
        accentTitle: Color,
        background: Color,
        onBackground: Color,
        surface: Color,
        onSurface: Color,
        border: Color,
        muted: Color,
        error: Color,
        inkOnAccent: Color? = nil,
        secondary: Color? = nil,
        track: Color? = nil,
        backgroundEnd: Color? = nil,
        accentText: Color? = nil
    ) {
        self.accent = accent
        self.onAccent = onAccent
        self.accentTitle = accentTitle
        self.background = background
        self.onBackground = onBackground
        self.surface = surface
        self.onSurface = onSurface
        self.border = border
        self.muted = muted
        self.error = error
        self.themesSemantics = false
        self.inkOnAccent = inkOnAccent
        self.secondary = secondary
        self.track = track
        self.backgroundEnd = backgroundEnd
        self.accentText = accentText
    }
}

// MARK: - Environment

/// SwiftUI environment key holding the active `Appearance`. Set once at the
/// SDUI render root in `OfferSheetView`; read by any `ViewModifier` that
/// needs to resolve `SDUIColor.appearance(_)`.
@available(iOS 17.0, *)
private struct SDUIAppearanceKey: EnvironmentKey {
    static let defaultValue: Appearance = .default
}

@available(iOS 17.0, *)
extension EnvironmentValues {
    var sduiAppearance: Appearance {
        get { self[SDUIAppearanceKey.self] }
        set { self[SDUIAppearanceKey.self] = newValue }
    }
}

/// SwiftUI environment holding the color-binding values dictionary
/// (`context.values` plus per-render overrides like `offerDominantColor`).
/// Lets generic `ViewModifier`s — which have no `SDUIContext` — resolve
/// `SDUIColor.binding(_)` (e.g. for `gradientBorder`). Set at the SDUI render
/// root and refreshed per element where row-scoped overrides apply.
@available(iOS 17.0, *)
private struct SDUIColorValuesKey: EnvironmentKey {
    static let defaultValue: [String: String] = [:]
}

@available(iOS 17.0, *)
extension EnvironmentValues {
    var sduiColorValues: [String: String] {
        get { self[SDUIColorValuesKey.self] }
        set { self[SDUIColorValuesKey.self] = newValue }
    }
}

/// SwiftUI environment carrying the active render `SDUIContext` and the
/// current row `Offer`, for the modifiers that render a sub-element themselves
/// (a `rotation3D` back face). Set per element in the renderer's `body`. The
/// style's `overlay` and `backgroundElement` render in the renderer instead, so
/// ordinary elements never read this and a new value invalidates none of them.
@available(iOS 17.0, *)
struct SDUIRenderEnvironment {
    weak var context: SDUIContext?
    var offer: Offer?
    /// The `categories` chip in scope, for the detached renderers.
    var category: String?
    /// The `instructions` step in scope, for the same detached renderers.
    var instructionStep: Instruction?
}

@available(iOS 17.0, *)
private struct SDUIRenderEnvironmentKey: EnvironmentKey {
    static let defaultValue = SDUIRenderEnvironment()
}

@available(iOS 17.0, *)
extension EnvironmentValues {
    var sduiRenderEnvironment: SDUIRenderEnvironment {
        get { self[SDUIRenderEnvironmentKey.self] }
        set { self[SDUIRenderEnvironmentKey.self] = newValue }
    }
}

/// How far the enclosing carousel card is from the centered card, as an integer
/// distance (`abs(index - currentIndex)`). Set per card in `renderForEach` so
/// descendant `scrollFade` layers (brand-color fill, checkmark badge) know
/// whether they belong to the focused card without any scroll geometry.
///
/// Default `0` (== centered) so static / non-carousel contexts render fade
/// layers at full `centeredOpacity`, matching the pre-existing "no scroll
/// context → show the layer" behavior.
@available(iOS 17.0, *)
private struct SDUIScrollFadeDistanceKey: EnvironmentKey {
    static let defaultValue: Double = 0
}

/// Width of the carousel viewport. Nil outside a centered offer carousel so
/// ordinary `scrollTransition` elements keep SwiftUI's native phase.
@available(iOS 17.0, *)
private struct SDUICarouselViewportWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

@available(iOS 17.0, *)
extension EnvironmentValues {
    var sduiScrollFadeDistance: Double {
        get { self[SDUIScrollFadeDistanceKey.self] }
        set { self[SDUIScrollFadeDistanceKey.self] = newValue }
    }

    var sduiCarouselViewportWidth: CGFloat? {
        get { self[SDUICarouselViewportWidthKey.self] }
        set { self[SDUICarouselViewportWidthKey.self] = newValue }
    }
}

/// Whether the enclosing scroll view centers its snapped cards
/// (`scrollAlignment: center`) and so needs the first offer card's laid-out
/// width. Set by `renderScrollView` on the carousel content; `renderForEach`
/// only attaches the measuring `GeometryReader` when it is true, so legacy
/// templates do no extra layout work.
@available(iOS 17.0, *)
private struct SDUIMeasuresCarouselItemWidthKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

@available(iOS 17.0, *)
extension EnvironmentValues {
    var sduiMeasuresCarouselItemWidth: Bool {
        get { self[SDUIMeasuresCarouselItemWidthKey.self] }
        set { self[SDUIMeasuresCarouselItemWidthKey.self] = newValue }
    }
}

/// The enclosing offer carousel's card frames; nil outside one, and reset by every nested scroll view.
@available(iOS 17.0, *)
private struct SDUIOfferCardFramesKey: EnvironmentKey {
    static let defaultValue: SDUIOfferCardFrames? = nil
}

@available(iOS 17.0, *)
extension EnvironmentValues {
    var sduiOfferCardFrames: SDUIOfferCardFrames? {
        get { self[SDUIOfferCardFramesKey.self] }
        set { self[SDUIOfferCardFramesKey.self] = newValue }
    }
}

/// Whether an enclosing offer row OWNS the impression decision for this offer.
///
/// True for every offer row, including a silenced one. A creative inside a row
/// always stands down: inside a probing row it would double-report, and inside
/// a silenced row it would report what the variant asked to suppress.
@available(iOS 17.0, *)
private struct SDUIInsideOfferRowKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

@available(iOS 17.0, *)
extension EnvironmentValues {
    var sduiInsideOfferRow: Bool {
        get { self[SDUIInsideOfferRowKey.self] }
        set { self[SDUIInsideOfferRowKey.self] = newValue }
    }
}

/// Whether the offer row this element sits in prints its advertiser's name, so its offer images stay silent.
@available(iOS 17.0, *)
private struct SDUIRowDrawsAdvertiserNameKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

@available(iOS 17.0, *)
extension EnvironmentValues {
    var sduiRowDrawsAdvertiserName: Bool {
        get { self[SDUIRowDrawsAdvertiserNameKey.self] }
        set { self[SDUIRowDrawsAdvertiserNameKey.self] = newValue }
    }
}

/// Whether this element is a button's label. A glyph there may be the
/// button's only name; anywhere else it is decorative.
@available(iOS 17.0, *)
private struct SDUIInsideControlKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

@available(iOS 17.0, *)
extension EnvironmentValues {
    var sduiInsideControl: Bool {
        get { self[SDUIInsideControlKey.self] }
        set { self[SDUIInsideControlKey.self] = newValue }
    }
}

/// The state machine's current state, as a plain VALUE.
///
/// The context is carried by reference, and SwiftUI does
/// not track a read through it: on a state change the renderer rebuilds an
/// identical `SDUIStyleModifier` around an identical environment value, so the
/// modifier body is skipped and keeps the state it mounted with. A per-state
/// style then never moved on a mounted sheet, which is the only place it is
/// ever used.
@available(iOS 17.0, *)
private struct SDUICurrentStateKey: EnvironmentKey {
    static let defaultValue: String = ""
}

@available(iOS 17.0, *)
extension EnvironmentValues {
    var sduiCurrentState: String {
        get { self[SDUICurrentStateKey.self] }
        set { self[SDUICurrentStateKey.self] = newValue }
    }
}
