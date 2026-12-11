//
//  SDUIElement.swift
//  Encore
//
//  SDUI element types - text, images, layout, shapes, scroll, data
//

import SwiftUI

// MARK: - Text Elements

struct SDUIText: Decodable {
    var text: String
    var font: SDUIFont?
    var color: SDUIColor?
    var alignment: SDUIAlignment?
    var lineSpacing: CGFloat?
    /// Line height multiplier (e.g., 1.2 = 120% of font size)
    ///
    /// ⚠️ ADDITIVE, and clamped at zero: this is EXTRA leading on top of the
    /// font's natural line height, so `1.1` on a 28pt font renders 33.5 + 2.8 =
    /// 36.3pt, not the 30.8pt a design tool means by "line-height 1.1". It also
    /// cannot express anything TIGHTER than the font's own leading. Kept as-is
    /// because ~13 shipped variants are authored against it; use
    /// `lineHeightMultiple` for a value read off a design.
    var lineHeight: CGFloat?
    /// TOTAL line height as a multiple of font size — the way Figma, CSS and
    /// every other design tool define it. `1.1` on a 28pt font means 30.8pt
    /// between baselines, whether that is looser or tighter than SF Pro's
    /// natural 33.5pt.
    ///
    /// A separate field rather than a fix to `lineHeight`, because changing that
    /// field's meaning would silently re-flow every variant already authored
    /// against its additive behaviour. Wins over both of the others when set.
    var lineHeightMultiple: CGFloat?
    var lineLimit: Int?
    var multilineAlignment: SDUIAlignment?
    var strikethrough: Bool?
    /// Underlines the whole run. What makes a terms link read as a link, since
    /// the vocabulary has no link element of its own.
    var underline: Bool?
    /// Color for `*marked*` runs inside the resolved text.
    ///
    /// `segments` can only style text the SERVER splits up; a value substituted
    /// from a single placeholder (`${rewardHeadline}`) arrives as one opaque
    /// string, so the only place to say "accent this word" is the copy itself.
    /// Set this and write the copy as `"We got a *gift* for you"`.
    ///
    /// Nil (or copy with no markers) renders exactly as before — the markers
    /// are only consumed when there is a color to apply.
    var highlightColor: SDUIColor?
    var style: SDUIStyle?
    /// Ticking time text (trigger mounts). When set, `text` is ignored.
    var countdown: SDUICountdown?
    /// Rolls the first number in the resolved text up from `from` (Phase 0). Reduce Motion shows the final text.
    @SDUIOptionalBox var countUp: SDUICountUp? = nil
    /// Shrinks to fit one line, down to this factor, before truncating.
    var minimumScaleFactor: CGFloat?
    /// Fits the text the way a print layout does: the largest size from `font.size` down to `minSize`, in `step`
    /// points, at which it wraps into at most `lines` lines inside `width` x `height`. Nil (every shipped variant)
    /// keeps SwiftUI's own shrinking.
    @SDUIOptionalBox var fit: SDUITextFit? = nil
    /// Trigger trees: texts sharing this key shrink by one factor and keep their relative sizes.
    var scaleGroup: String?

    // For dynamic text that references context data
    var textBinding: SDUITextBinding?

    // For concatenated styled text (e.g., "Get 1 month" + " for free" with different colors)
    var segments: [SDUITextSegment]?

    // NEW: Look up text from a textMap based on a stored value
    // e.g., textMapKey: "answerTitles" looks up textMaps["answerTitles"][values[textMapValueKey]]
    var textMapKey: String?

    // Which value key to use for the lookup (defaults to textMapKey if not specified)
    var textMapValueKey: String?

    /// Read text directly from context.values[valueKey].
    /// Used for displaying runtime-set values (e.g., error messages from native validation).
    /// Unlike textMapKey (server-side lookup tables) or template variables (OfferContext),
    /// this reads from the mutable state machine values dictionary.
    var valueKey: String?
    /// A key into the offer's `displayProperties`, e.g. "eligibilityNote". Row-scoped:
    /// inside a `forEach` it reads THAT row. Empty when the offer carries no such key,
    /// so pair it with `hasOfferProperty`.
    ///
    /// A variant using this must still author `"text": ""`. `text` is required, so
    /// omitting it fails the whole variant, and an SDK that predates this key ignores it
    /// and renders `text`, so anything else there prints under every offer on every
    /// older install.
    var propertyKey: String?
    /// Amendment 5: capitals after every substitution, by root rules. Sheet only; any other value draws as written.
    @SDUIOptionalBox var textCase: SDUITextCase? = nil

    init(text: String = "", font: SDUIFont? = nil, color: SDUIColor? = nil, alignment: SDUIAlignment? = nil, lineSpacing: CGFloat? = nil, lineHeight: CGFloat? = nil, lineLimit: Int? = nil, multilineAlignment: SDUIAlignment? = nil, style: SDUIStyle? = nil, textBinding: SDUITextBinding? = nil, segments: [SDUITextSegment]? = nil, textMapKey: String? = nil, textMapValueKey: String? = nil, valueKey: String? = nil, propertyKey: String? = nil) {
        self.text = text
        self.font = font
        self.color = color
        self.alignment = alignment
        self.lineSpacing = lineSpacing
        self.lineHeight = lineHeight
        self.lineLimit = lineLimit
        self.multilineAlignment = multilineAlignment
        self.style = style
        self.textBinding = textBinding
        self.segments = segments
        self.textMapKey = textMapKey
        self.textMapValueKey = textMapValueKey
        self.valueKey = valueKey
        self.propertyKey = propertyKey
    }
}

/// A text's served casing. Root (language-neutral) rules, never the device locale: an English fallback inside a
/// Turkish response must not read "GİFT". Known limit: Turkish and Azerbaijani dotted capitals (HQ-0969).
enum SDUITextCase: Equatable {
    case uppercase
    /// Any other value, or any value in a trigger mount: the text as written. Never a decode failure.
    case asWritten

    func apply(_ text: String) -> String {
        switch self {
        case .uppercase: return text.uppercased()
        case .asWritten: return text
        }
    }
}

extension SDUITextCase: Decodable {
    init(from decoder: Decoder) throws {
        let value = try? decoder.singleValueContainer().decode(String.self)
        self = !decoder.isTriggerMount && value == "uppercase" ? .uppercase : .asWritten
    }
}

extension SDUIText {
    /// `text` in this element's served casing.
    func cased(_ text: String) -> String { textCase?.apply(text) ?? text }
}

/// A segment of styled text for concatenation
struct SDUITextSegment: Decodable {
    var text: String
    /// A key into the offer's `displayProperties`. Same rules as `SDUIText.propertyKey`.
    var propertyKey: String?
    var font: SDUIFont?
    var color: SDUIColor?
    
    // For dynamic text binding
    var textBinding: SDUITextBinding?
}

enum SDUITextBinding: String, Decodable {
    case offerAdvertiserName
    case offerDescription
    case offerPerk
    case offerCtaText
    /// The creative's short guidance phrases, e.g. "sign up, create registry".
    /// Empty when the creative carries none, so gate the line on
    /// `hasOfferAttribute: quickInstructions`.
    case offerQuickInstructions
    /// The offer's price pair, free text on the campaign. Filled on 7 and 2 of
    /// 69 live campaigns, so a variant using either must tolerate an empty string.
    case offerNewPrice
    case offerOldPrice
    case titleText
    case accentTitleText
    case subtitleText
    /// The category being iterated by a `categories` forEach. Empty outside one.
    case categoryName
    /// The step being iterated by an `instructions` forEach. Empty outside one.
    case instructionTitle
    case instructionSubtitle
    /// Empty on a step that carries no button copy, which most do not.
    case instructionCtaText
    /// The step's 1-based place in the offer's steps, so a variant can number them.
    case instructionNumber
}

// MARK: - Image Elements

/// A print-style text fit (`SDUIText.fit`), measured with TextKit as a printed layout is, not SwiftUI's shrink.
struct SDUITextFit: Decodable, Equatable {
    let lines: Int
    let minSize: CGFloat
    let width: CGFloat
    let height: CGFloat
    var step: CGFloat?
    /// `center` (default) centres the measured block in the box; `top` and `bottom` set it at that edge.
    var vertical: String?

    /// The text's attributes at `factor`: the font scaled, its tracking as kern, word-wrapped lines aligned as given
    /// (a line narrower than the box sits at that edge; centred by default).
    func attributes(font: SDUIFont, factor: CGFloat, color: UIColor, alignment: NSTextAlignment = .center) -> [NSAttributedString.Key: Any] {
        let para = NSMutableParagraphStyle()
        para.alignment = alignment
        para.lineBreakMode = lines > 1 ? .byWordWrapping : .byTruncatingTail
        var a: [NSAttributedString.Key: Any] = [.font: font.uiFont(scale: factor), .foregroundColor: color, .paragraphStyle: para]
        if let tracking = font.tracking { a[.kern] = tracking * factor }
        return a
    }

    /// The factor on `font` that fits `text`, 1 when it fits at its own size.
    func factor(for text: String, font: SDUIFont) -> CGFloat {
        // Served values bound the loop, so a huge size or a tiny step can't stall the main thread: at most 200 measures.
        guard font.size.isFinite, font.size > 0, minSize.isFinite, width.isFinite, height.isFinite else { return 1 }
        let floor = max(minSize, 0)
        let step = max(step ?? 1, 0.05, (font.size - floor) / 200)
        var size = font.size
        while size > floor {
            let factor = size / font.size
            let ui = font.uiFont(scale: factor)
            var attributes: [NSAttributedString.Key: Any] = [.font: ui]
            if let tracking = font.tracking { attributes[.kern] = tracking * factor }
            let bounds = (text as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                         options: [.usesLineFragmentOrigin], attributes: attributes, context: nil)
            if bounds.height <= ui.lineHeight * CGFloat(lines) + 1, bounds.height <= height + 1 { return factor }
            size -= step
        }
        return floor / font.size
    }
}

struct SDUISystemImage: Decodable {
    let systemName: String
    var font: SDUIFont?
    var color: SDUIColor?
    var style: SDUIStyle?
    /// SF Symbol animation on appear (e.g., "bounce")
    var symbolEffect: String?
}

struct SDUIAsyncImage: Decodable {
    var urlBinding: SDUICreativeBinding?
    var url: String?
    var aspectRatio: CGFloat?
    var contentMode: SDUIContentMode?
    var placeholderColor: SDUIColor?
    var style: SDUIStyle?
    /// Shown while loading, when `url` resolves empty, and on a load error.
    var fallback: SDUIElement?
    /// Set, the image stretches to its frame between these insets (points of the image's own size)
    /// instead of keeping its aspect ratio. Written by the trigger host for a shape image.
    var capInsets: SDUIHostCapInsets?
    /// Sheet only, written by the skin: the picture fits in this box centred over the fallback, which keeps the layout.
    var floatFrame: SDUIFloatFrame?
}

struct SDUIFloatFrame: Decodable, Equatable {
    let width: CGFloat
    let height: CGFloat
}

/// Cap insets read only in a trigger mount, where the host writes them; a sheet ignores them.
struct SDUIHostCapInsets: Decodable {
    let edgeInsets: EdgeInsets?

    init(from decoder: Decoder) throws {
        edgeInsets = decoder.isTriggerMount ? try SDUIPadding(from: decoder).edgeInsets : nil
    }
}

/// Renders the host app's bundle icon in place. No network, no async — the
/// icon is read from `Bundle.main` at render time, so it always matches the
/// icon the user sees on their home screen (including alternate icons if the
/// host app switches them at runtime).
struct SDUIAppIcon: Decodable {
    var style: SDUIStyle?
}

struct SDUIAsyncVideo: Decodable {
    var urlBinding: SDUICreativeBinding?
    var url: String?
    var contentMode: SDUIContentMode?
    var style: SDUIStyle?
}

enum SDUICreativeBinding: String, Decodable {
    case offerPrimaryCreative
    case offerLogoImage
    /// The campaign hero, falling back to the creative image. Does NOT fire the
    /// impression: `offerPrimaryCreative` stays the one probe.
    case offerHeroImage
    /// The image of the step an `instructions` loop is on. Empty outside one.
    case instructionImage
}

enum SDUIContentMode: String, Decodable {
    case fit, fill
    
    var contentMode: ContentMode {
        switch self {
        case .fit: return .fit
        case .fill: return .fill
        }
    }
}

// MARK: - Element Identity

/// The served `elementId` (`e<n>`), echoed on taps so session replay can name the node.
/// Tolerant: anything but `e<n>` reads as absent rather than failing the template or the event.
struct SDUIElementID: Decodable, Equatable {
    let value: String?

    init(_ value: String?) { self.value = value }

    init(from decoder: Decoder) throws {
        let raw = try? decoder.singleValueContainer().decode(String.self)
        value = raw.flatMap { $0.range(of: "^e(0|[1-9][0-9]*)$", options: .regularExpression) == nil ? nil : $0 }
    }
}

// MARK: - Layout Elements

struct SDUIButton: Decodable {
    var content: SDUIElement
    let action: SDUIAction
    var style: SDUIStyle?
    var disabled: Bool?
    var elementId: SDUIElementID?
    /// Spoken label and hint; a trigger tree sets them from `${...}` copy.
    var accessibilityLabel: String?
    var accessibilityHint: String?
    /// Press feedback (scale, eased).
    var pressedStyle: SDUIPressedStyle?
    /// Seconds the button must be HELD before `action` fires. Absent means a
    /// plain tap, which is every button shipped today.
    ///
    /// It rides `button` rather than being a new element for the same reason
    /// `columns` rides `forEach`: an SDK that predates this ignores the unknown
    /// field and the button still works, as a tap. A new element case would
    /// fail the whole config.
    var holdDuration: Double?
    /// State entered while the hold is IN PROGRESS, and left again if the hold
    /// is abandoned.
    ///
    /// This is what gives a hold its feedback, and it is why the gesture ships
    /// beside the animation work rather than after it: with `stateStyles` the
    /// lid lifts as the user presses and falls back when they let go, authored
    /// entirely in the template.
    ///
    /// The button must stay RENDERED in that state. Unmounting it, say from a
    /// `conditional` on `stateEquals`, cancels the gesture mid-press, so the
    /// hold never completes and each attempt only flickers the state.
    var onHoldState: String?
    /// Set by the sheet skin on an icon button whose icon became an image: the tap area grows to at least this
    /// square around the button's centre, and its layout does not. A served variant never carries it; a trigger ignores it.
    var touchTarget: CGFloat?

    /// Whether this button is held rather than tapped.
    var isHoldButton: Bool { resolvedHoldDuration != nil }

    /// The hold length, clamped.
    ///
    /// Below 50ms is not a hold, it is a tap with extra steps, and authoring it
    /// as one would make the gesture feel broken rather than fast. The ceiling
    /// stops a typo parking a finger on screen for a minute.
    var resolvedHoldDuration: Double? {
        guard let holdDuration, holdDuration > 0 else { return nil }
        return min(max(holdDuration, 0.05), 10)
    }
}

struct SDUIStack: Decodable {
    var children: [SDUIElement]
    var spacing: CGFloat?
    var alignment: SDUIAlignment?
    var style: SDUIStyle?
    /// If true, render via `LazyVStack` / `LazyHStack` instead of the eager
    /// `VStack` / `HStack`. Lazy variants materialize child views only as
    /// they approach the viewport, so row `.onAppear` correlates with
    /// on-screen visibility rather than parent mount. Needed for correct
    /// impression tracking on long scrolling lists. Default false.
    var lazy: Bool?
    /// A layer the sheet skin added (a backgroundImage); a picture in it over the pixel cap is dropped.
    var skinLayer: Bool?
    /// The authored `elementId` as served, kept raw for a scene's `handOff` target (§10), apart from the replay id.
    var elementId: SDUIAuthoredID?
}

/// An authored `elementId` string, raw. Anything but a string reads as absent, so it never fails the element.
struct SDUIAuthoredID: Decodable, Equatable {
    let value: String?

    init(_ value: String?) { self.value = value }

    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(String.self)
    }
}

struct SDUISpacer: Decodable {
    var minLength: CGFloat?
    var style: SDUIStyle?
}

struct SDUIGroup: Decodable {
    var content: SDUIElement
    var style: SDUIStyle?
}

// MARK: - Input Elements

struct SDUITextField: Decodable {
    /// Key in SDUIContext.values to bind this field to
    let valueKey: String
    var placeholder: String?
    var keyboardType: SDUIKeyboardType?
    var textContentType: SDUITextContentType?
    var style: SDUIStyle?
}

struct SDUIToggle: Decodable {
    /// Key in SDUIContext.values to bind ("true"/"false")
    let valueKey: String
    /// Label element rendered beside the checkbox
    var label: SDUIElement
    var style: SDUIStyle?
}

struct SDUISlideButton: Decodable {
    /// Text displayed on the track when active
    let text: String
    /// Text displayed when disabled (e.g., "Enter Email")
    var disabledText: String?
    /// Action triggered when slide completes
    let action: SDUIAction
    /// Track background color
    var trackColor: SDUIColor?
    /// Thumb color (active state)
    var thumbColor: SDUIColor?
    /// Text color
    var textColor: SDUIColor?
    /// When set, slide is disabled until context.values[key] is non-empty
    var requiredValueKey: String?
    var style: SDUIStyle?
    var elementId: SDUIElementID?
}

/// Optional styling for the compact page indicator. All fields are optional;
/// `{"compactPageIndicator": {}}` renders with the appearance-derived defaults
/// (active = `appearance.accent`), so existing variants keep their look.
struct SDUICompactPageIndicator: Decodable {
    /// Color of the active dot. Falls back to `appearance.accent`.
    var activeColor: SDUIColor?
    /// Color of inactive dots. Falls back to the default indicator gray.
    var inactiveColor: SDUIColor?
}

enum SDUIKeyboardType: String, Decodable {
    case emailAddress

    var uiKeyboardType: UIKeyboardType {
        switch self {
        case .emailAddress: return .emailAddress
        }
    }
}

enum SDUITextContentType: String, Decodable {
    case emailAddress

    var uiTextContentType: UITextContentType {
        switch self {
        case .emailAddress: return .emailAddress
        }
    }
}

// MARK: - Shape Elements

enum SDUIShapeType: String, Decodable {
    case rectangle
    case roundedRectangle
    case circle
    case capsule
    /// Fills its frame, non-square allowed.
    case ellipse
}

struct SDUIShape: Decodable {
    let type: SDUIShapeType
    var cornerRadius: CGFloat?
    var fillColor: SDUIColor?
    var style: SDUIStyle?
    /// A stroke drawn inside the frame.
    var strokeColor: SDUIColor?
    var strokeWidth: CGFloat?
}

enum SDUIGradientDirection: String, Decodable {
    case topToBottom
    case bottomToTop
    case leadingToTrailing
    case trailingToLeading
    
    var startPoint: UnitPoint {
        switch self {
        case .topToBottom: return .top
        case .bottomToTop: return .bottom
        case .leadingToTrailing: return .leading
        case .trailingToLeading: return .trailing
        }
    }
    
    var endPoint: UnitPoint {
        switch self {
        case .topToBottom: return .bottom
        case .bottomToTop: return .top
        case .leadingToTrailing: return .trailing
        case .trailingToLeading: return .leading
        }
    }
}

struct SDUIGradient: Decodable {
    let colors: [SDUIColorStop]
    /// Required for a linear gradient, exactly as before; a radial one has none.
    let direction: SDUIGradientDirection
    var style: SDUIStyle?
    var type: SDUIGradientType?
    var startRadius: CGFloat?
    var endRadius: CGFloat?

    private enum CodingKeys: String, CodingKey { case colors, direction, style, type, startRadius, endRadius }

    init(colors: [SDUIColorStop], direction: SDUIGradientDirection, style: SDUIStyle? = nil) {
        self.colors = colors
        self.direction = direction
        self.style = style
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        colors = try container.decode([SDUIColorStop].self, forKey: .colors)
        style = try container.decodeIfPresent(SDUIStyle.self, forKey: .style)
        type = try container.decodeIfPresent(SDUIGradientType.self, forKey: .type)
        startRadius = try container.decodeIfPresent(CGFloat.self, forKey: .startRadius)
        endRadius = try container.decodeIfPresent(CGFloat.self, forKey: .endRadius)
        // A radial gradient is centred, so it has no direction; a linear one still requires it.
        if type == .radial {
            direction = try container.decodeIfPresent(SDUIGradientDirection.self, forKey: .direction) ?? .topToBottom
        } else {
            direction = try container.decode(SDUIGradientDirection.self, forKey: .direction)
        }
    }
}

struct SDUIColorStop: Decodable {
    let color: SDUIColor
    let opacity: CGFloat?
    
    static func color(_ color: SDUIColor, opacity: CGFloat = 1.0) -> SDUIColorStop {
        SDUIColorStop(color: color, opacity: opacity)
    }
}

// MARK: - Effect Elements

/// Native confetti. SDUI JSON can't express particle systems, so this element
/// is a thin data shell that the renderer maps to a native view (see
/// `ConfettiView`).
///
/// Two independent layers: a one-shot BURST (`intensity`/`duration`) for motion
/// on appear, and a settled SCATTER (`scatter`) that stays put. Use both when
/// the screen should animate in AND still look decorated while it's read.
///
/// Every field is optional so `{"confetti": {}}` is valid and renders a lively
/// default burst.
struct SDUIConfetti: Decodable {
    /// Hex colors for the confetti pieces. Nil or empty falls back to a festive
    /// multicolor palette.
    var colors: [String]?
    /// Total particle birth rate (pieces per second) spread across the colors.
    /// Nil defaults to a lively-but-not-overwhelming burst.
    var intensity: Int?
    /// Seconds the emitter emits before it stops (birthRate → 0) and settles.
    /// It's a one-shot burst, not a loop. Nil defaults to ~2.5s.
    var duration: Double?
    /// Fraction (0...1) of the container height where the emission line/point
    /// sits; particles fall DOWN from there. 0 = top edge (default), 0.5 =
    /// vertical center, 1 = bottom. Nil defaults to 0 so existing behavior is
    /// unchanged.
    var originY: Double?
    /// Fraction (0...1) of the container width for a POINT burst. Nil = the
    /// default full-width LINE (rain across the whole top). When set (e.g. 0.5),
    /// confetti sprays from a single point centered at `width * originX` and
    /// fans outward — a top-center burst.
    var originX: Double?
    /// Number of SETTLED decorative pieces drawn into the view and left there.
    ///
    /// The burst is one-shot: it emits for `duration`, the pieces fall away, and
    /// seconds later the screen has no confetti at all — and because a
    /// `CAEmitterLayer` is composited by the render server, it never shows up in
    /// a screenshot either. `scatter` is the persistent half: real drawn
    /// content, stable across redraws, present the whole time the screen is up.
    ///
    /// Nil or 0 keeps burst-only behavior, so existing variants are unchanged.
    var scatter: Int?
    /// Fraction (0...1) of the container height the settled `scatter` spans,
    /// measured from the top. Nil defaults to 0.45 — the upper third plus the
    /// headline it decorates. Ignored when `scatter` is nil/0.
    var scatterHeight: Double?
    /// Participates in layout/frame like other elements.
    var style: SDUIStyle?
}

// MARK: - Scroll Elements

struct SDUIScrollView: Decodable {
    var content: SDUIElement
    var axis: SDUIScrollAxis?
    var showsIndicators: Bool?
    var style: SDUIStyle?
    /// Content margins for scroll content. With `scrollAlignment: center` the
    /// horizontal value is only the fallback used until the viewport and item
    /// widths are measured.
    var contentMargins: SDUIPadding?
    /// Whether to use view-aligned scroll target behavior (for paging)
    var scrollTargetBehavior: SDUIScrollTargetBehavior?
    /// Where a snapped card sits in the viewport. Absent == `leading` (today's
    /// behavior). `center` derives the horizontal content margin from the
    /// measured viewport width and the first offer card's width, so a
    /// fixed-width card is centered on every screen width. Horizontal +
    /// `scrollTargetBehavior` + an offers `forEach` only; ignored otherwise.
    var scrollAlignment: SDUIScrollAlignment?
    var elementId: SDUIElementID?

    private enum CodingKeys: String, CodingKey {
        case content, axis, showsIndicators, style, contentMargins, scrollTargetBehavior, scrollAlignment, elementId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        content = try container.decode(SDUIElement.self, forKey: .content)
        axis = try container.decodeIfPresent(SDUIScrollAxis.self, forKey: .axis)
        showsIndicators = try container.decodeIfPresent(Bool.self, forKey: .showsIndicators)
        style = try container.decodeIfPresent(SDUIStyle.self, forKey: .style)
        contentMargins = try container.decodeIfPresent(SDUIPadding.self, forKey: .contentMargins)
        scrollTargetBehavior = try container.decodeIfPresent(SDUIScrollTargetBehavior.self, forKey: .scrollTargetBehavior)
        // Tolerant: a value this SDK does not know (a future alignment, or a
        // non-string) reads as "unset" rather than failing the whole template.
        scrollAlignment = (try? container.decodeIfPresent(SDUIScrollAlignment.self, forKey: .scrollAlignment)) ?? nil
        elementId = (try? container.decodeIfPresent(SDUIElementID.self, forKey: .elementId)) ?? nil
    }
}

enum SDUIScrollTargetBehavior: String, Decodable {
    case viewAligned
    case paging
}

/// Where a snapped scroll item sits in the viewport. See `SDUIScrollView.scrollAlignment`.
enum SDUIScrollAlignment: String, Decodable {
    case leading
    case center
}

// MARK: - Data Elements

struct SDUIForEach: Decodable {
    let dataSource: SDUIDataSource
    let itemTemplate: SDUIElement
    /// The host list to loop over, with `dataSource: hostList`.
    var list: String?
    var limit: Int?
    /// How many rows to SKIP before the first one rendered. Absent means none.
    ///
    /// Applied before `limit`, so the two together are a window: the box is
    /// `limit: 3`, and "the gifts that did not fit" is `offset: 3`. The
    /// workaround it retires was a `not` over an `or` of `offerIndexEquals`,
    /// which hardcoded the box size in two places with nothing to catch a
    /// change.
    ///
    /// Offers only, like `limit`. Neither applies to `pageIndicators`, which
    /// counts pages rather than listing them.
    var offset: Int?
    /// Lay the rows out in this many columns instead of one flat run.
    ///
    /// Absent means the run stays flat, which is what every shipped variant
    /// gets. A grid is a LAYOUT over the same data, so it rides `forEach`
    /// rather than being its own element: `limit`, `offset`, `style` and the
    /// impression probe all keep working unchanged, and an SDK that predates
    /// this renders the same offers in one column.
    ///
    /// A static grid is not this. Nested `hStack`s already express a FIXED
    /// count; what could not be expressed is two columns over a count only the
    /// server knows.
    var columns: Int?
    /// Gap between grid cells, on both axes. Absent means none, matching a
    /// stack whose `spacing` is absent.
    var gridSpacing: CGFloat?
    var style: SDUIStyle?
    /// Whether these rows report impressions. Absent means `row`.
    ///
    /// `off` means NO impression from this loop, including from a creative
    /// inside it. Anything else would make the value's own name a lie.
    ///
    /// Decode-only today: no served variant sets it. It exists so a second
    /// offer loop that is a picker rather than a card can be silenced without
    /// another release across both natives and the five wrappers.
    var impressionProbe: SDUIImpressionProbe?

    private enum CodingKeys: String, CodingKey {
        case dataSource, list, itemTemplate, limit, offset, columns, gridSpacing, style, impressionProbe, filter
    }

    /// Hand-written for one reason: an unrecognised `impressionProbe` decodes as
    /// absent instead of failing the whole config.
    ///
    /// Strict decode would defeat the field's own purpose. The day a third value
    /// is added, every build shipped before it would drop the entire variant and
    /// fall back to a sheet that probes rows anyway, so the operator would lose
    /// the design AND still get the impressions they asked to suppress. Absent
    /// is the legacy behaviour, so landing there is what an older client does.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dataSource = try container.decode(SDUIDataSource.self, forKey: .dataSource)
        list = try container.decodeIfPresent(String.self, forKey: .list)
        itemTemplate = try container.decode(SDUIElement.self, forKey: .itemTemplate)
        limit = try container.decodeIfPresent(Int.self, forKey: .limit)
        offset = try container.decodeIfPresent(Int.self, forKey: .offset)
        columns = try container.decodeIfPresent(Int.self, forKey: .columns)
        gridSpacing = try container.decodeIfPresent(CGFloat.self, forKey: .gridSpacing)
        style = try container.decodeIfPresent(SDUIStyle.self, forKey: .style)
        impressionProbe = try? container.decodeIfPresent(SDUIImpressionProbe.self, forKey: .impressionProbe)
        filter = try container.decodeIfPresent(SDUICondition.self, forKey: .filter)
    }

    /// The DISPLAY index the first rendered row sits at.
    var windowStart: Int { max(offset ?? 0, 0) }

    /// How many columns the rows are laid out in. Nil means a flat run.
    ///
    /// Clamped at BOTH ends. Zero or negative would render an empty screen;
    /// the ceiling is what stops a typo taking the host app down, because the
    /// renderer pads the final row to a full width and `columns: 100000000`
    /// asks it to build a hundred million empty cells.
    ///
    /// Twelve because a sheet is phone-width: at 320pt that is a cell of about
    /// 26pt, and nothing legible is narrower.
    var resolvedColumns: Int? {
        guard let columns else { return nil }
        return min(max(columns, 1), 12)
    }

    /// The DISPLAY index of the row sitting at `windowIndex` in this window.
    ///
    /// NOT the position within the window. `focusedIndex`, the coverflow draw
    /// order and the scroll-fade distance are all display-space, so a window
    /// counting from its own start would make an offset sheet believe its first
    /// row was the centred card.
    func displayIndex(ofRowAt windowIndex: Int) -> Int { windowStart + windowIndex }

    /// Keeps only the offers this condition accepts, evaluated with each offer
    /// in scope. Applied AFTER the window, so `offset` and `limit` keep meaning
    /// a slice of the served list and the chip strip beside it still names every
    /// category that slice holds.
    ///
    /// A FIELD, so an older SDK ignores it and renders the run unfiltered, which
    /// is the whole list rather than a broken one.
    var filter: SDUICondition?

    /// The rows this loop renders: `offset` applied first, then `limit`.
    ///
    /// Both are clamped at zero, and that is not defensive tidying.
    /// `dropFirst` and `prefix` trap on a negative argument, so a variant
    /// carrying `"limit": -1` crashed the host app before this. The SDK's
    /// first rule is that it never does that.
    ///
    /// An `offset` past the end renders nothing, which is the right answer:
    /// there are no leftovers.
    func window<C: Collection>(_ all: C) -> [C.Element] {
        let rest = all.dropFirst(min(windowStart, all.count))
        guard let limit else { return Array(rest) }
        return Array(rest.prefix(max(limit, 0)))
    }
}

/// An attribute of a row's own campaign, readable by `equals`.
///
/// Every other row-aware condition (`isSelectedOffer`, `isFirstOffer`,
/// `offerIndexEquals`) tests position or selection. This is the only one that
/// tests what the campaign IS, which is what filter chips, a per-row mechanic
/// line and a per-card badge all need.
///
/// `hasFreeTrial` is NOT one of these: it resolves the publisher's own store
/// product, not the campaign's badge.
enum SDUIOfferAttribute: String, Decodable {
    /// `free_trial` or `discount`, nil when the backend labelled nothing.
    case badgeLabel
    case perk
    case advertiserName
    /// The primary creative's advertiser copy. 173 of 180 creatives carry one,
    /// so a card built on it needs to know about the seven that do not.
    case description
    /// The campaign's category, nil when it carries none. Compare against a
    /// `categories` chip to filter a row.
    case category
    /// The link the backend minted for this offer, nil when it minted none.
    /// Test it with `hasOfferAttribute`, not `equals`: a variant cannot know
    /// the URL, only whether there is one to share.
    case shareUrl
    /// The advertiser's terms link, nil when the campaign carries none. Gate the
    /// terms line on it: a link the SDK cannot open must not be drawn as one.
    case termsUrl
    /// The creative's short guidance phrases, nil when it carries none. Read as
    /// text through the `offerQuickInstructions` binding.
    case quickInstructions
    /// The creative's steps, as their count, nil when it carries none. Gate an
    /// `instructions` loop on it, so an offer with no steps can draw a fallback.
    case instructions
}

/// Which probe observed an offer. Mirrors Android's `SduiImpressionSource`.
enum SDUIImpressionSource: String {
    /// The `forEach` row container, present for every offer a variant renders.
    case row
    /// The primary creative, the fallback for an offer drawn outside a row.
    case creative
    /// A scene's card face (reported with `surface: "scene"`).
    case scene
}

/// Which probe an offer `forEach` carries.
enum SDUIImpressionProbe: String, Decodable {
    case row
    /// Named `off` rather than `none` so it cannot be confused with
    /// `Optional.none` at a comparison site.
    case off = "none"
}

enum SDUIDataSource: String, Decodable {
    case offers
    case pageIndicators
    /// The distinct categories of the offers on screen, in first-appearance
    /// order. Derived from the list, so a chip can never point at an empty one.
    case categories
    /// The scoped offer's own instruction steps, in authored order. Empty when
    /// the creative carries none.
    case instructions
    /// A list the trigger host supplies (`list` names it). Trigger mounts only.
    case hostList

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let source = SDUIDataSource(rawValue: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown data source \(raw)"))
        }
        if source == .hostList { try decoder.requireTriggerMount("dataSource hostList") }
        self = source
    }
}

struct SDUIConditional: Decodable {
    let condition: SDUICondition
    var ifTrue: SDUIElement
    var ifFalse: SDUIElement?
}

/// An operand for the generic `equals` condition: either a literal value or a
/// reference resolved at evaluation time.
///
/// - `{"value": "expensive"}` — literal string.
/// - `{"binding": "selectedAnswer"}` — `context.values["selectedAnswer"]`.
/// - `{"state": true}` — the current state name.
/// - `{"offerIndex": true}` — the current row offer's index (as a string).
/// - `{"offerAttribute": "badgeLabel"}` — an attribute of the current row's own
///   campaign, nil when the campaign does not carry it. Use `hasOfferAttribute`
///   to test presence instead of a value.
/// - `{"categoryName": true}` — the category the enclosing `categories` forEach
///   is on, nil outside one.
enum SDUIValueRef: Decodable {
    case literal(String)
    case binding(String)
    case state
    case offerIndex
    case offerAttribute(SDUIOfferAttribute)
    case categoryName

    private enum CodingKeys: String, CodingKey {
        case value, binding, state, offerIndex, offerAttribute, categoryName
    }

    init(from decoder: Decoder) throws {
        // Bare string literal: `"foo"`.
        if let single = try? decoder.singleValueContainer(),
           let str = try? single.decode(String.self) {
            self = .literal(str)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try? container.decode(String.self, forKey: .value) {
            self = .literal(value)
        } else if let key = try? container.decode(String.self, forKey: .binding) {
            self = .binding(key)
        } else if container.contains(.state) {
            self = .state
        } else if container.contains(.offerIndex) {
            self = .offerIndex
        } else if let attribute = try? container.decode(SDUIOfferAttribute.self, forKey: .offerAttribute) {
            self = .offerAttribute(attribute)
        } else if container.contains(.categoryName) {
            self = .categoryName
        } else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown value ref"))
        }
    }
}

indirect enum SDUICondition: Decodable {
    case hasMultipleOffers
    case isCurrentPage(index: Int)
    case isCurrentPageBinding // Uses context's current index

    // Generic state machine conditions
    case stateEquals(String)                      // currentState == value
    case valueEquals(key: String, value: String)  // values[key] == value
    case hasValue(String)                         // values[key] != nil

    /// True when the IAP product loaded into `offerContext.iap` has ANY
    /// introductory offer (free trial, pay-as-you-go, or pay-up-front). Use to
    /// gate intro-only UI (e.g., discount subtitle, strikethrough renewal price)
    /// so variants degrade cleanly when no intro is configured.
    case hasIntroOffer

    /// True when the IAP product's introductory offer is specifically a free
    /// trial (`paymentMode == .freeTrial`). Narrower than `hasIntroOffer` — use
    /// to branch price framing between "$0" and the intro's display price.
    case hasFreeTrial

    /// Row-aware: true when the current `forEach` offer's id matches
    /// `context.values[targetKey ?? "selectedOfferId"]`. Read-side pair to
    /// the `selectOffer` action — use to render per-card selected states
    /// (checkmark, accent border) inside a list of offers.
    case isSelectedOffer(targetKey: String?)

    // Generic boolean combinators
    case and([SDUICondition])
    case or([SDUICondition])
    case not(SDUICondition)
    /// True when both operands resolve to the same string.
    case equals(lhs: SDUIValueRef, rhs: SDUIValueRef)

    /// True when the current row's campaign carries that attribute.
    ///
    /// `equals` cannot express presence, because an unset operand never
    /// matches, so `not(equals(x, ""))` is true for both an absent value and a
    /// present one. A control whose action needs a field has to read that
    /// field, and `shareUrl` is the first one a variant cannot guess.
    case hasOfferAttribute(SDUIOfferAttribute)

    // Offer-position predicates (row-aware, against the current forEach offer)
    case isFirstOffer
    case isLastOffer
    case isMiddleOffer
    case offerIndexEquals(Int)
    /// True when the scoped offer carries a non-blank `displayProperties` value for this
    /// key. The gate for any `propertyKey` line.
    case hasOfferProperty(String)
    /// True inside an `instructions` loop when the step's subtitle is not blank
    /// and does not repeat its title. Many creatives copy the title into it.
    case hasInstructionSubtitle
    /// True inside an `instructions` loop when the step carries an image.
    case hasInstructionImage
    /// True when the host list has at least `min` items (trigger mounts).
    case listCountAtLeast(list: String, min: Int)

    private enum CodingKeys: String, CodingKey {
        case hasMultipleOffers, isCurrentPage, isCurrentPageBinding
        case stateEquals, valueEquals, hasValue
        case hasIntroOffer, hasFreeTrial
        case isSelectedOffer
        case and, or, not, equals
        case hasOfferAttribute, hasOfferProperty, hasInstructionSubtitle, hasInstructionImage
        case isFirstOffer, isLastOffer, isMiddleOffer, offerIndexEquals
        case listCountAtLeast
    }

    private struct ListCountData: Decodable {
        let list: String
        let min: Int
    }

    private struct CurrentPageData: Decodable {
        let index: Int
    }

    private struct ValueEqualsData: Decodable {
        let key: String
        let value: String
    }

    /// Payload for `isSelectedOffer`. Optional — `{"isSelectedOffer": {}}`
    /// defaults to checking `selectedOfferId`; pass `{"targetKey": "..."}`
    /// to read from a different key.
    private struct IsSelectedOfferData: Decodable {
        let targetKey: String?
    }

    private struct EqualsData: Decodable {
        let lhs: SDUIValueRef
        let rhs: SDUIValueRef
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.hasMultipleOffers) {
            self = .hasMultipleOffers
        } else if let data = try? container.decode(CurrentPageData.self, forKey: .isCurrentPage) {
            self = .isCurrentPage(index: data.index)
        } else if container.contains(.isCurrentPageBinding) {
            self = .isCurrentPageBinding
        } else if let state = try? container.decode(String.self, forKey: .stateEquals) {
            self = .stateEquals(state)
        } else if let data = try? container.decode(ValueEqualsData.self, forKey: .valueEquals) {
            self = .valueEquals(key: data.key, value: data.value)
        } else if let key = try? container.decode(String.self, forKey: .hasValue) {
            self = .hasValue(key)
        } else if container.contains(.hasIntroOffer) {
            self = .hasIntroOffer
        } else if container.contains(.hasFreeTrial) {
            self = .hasFreeTrial
        } else if container.contains(.isSelectedOffer) {
            // Support both `{"isSelectedOffer": {}}` (default key) and
            // `{"isSelectedOffer": {"targetKey": "customKey"}}`.
            let data = try? container.decode(IsSelectedOfferData.self, forKey: .isSelectedOffer)
            self = .isSelectedOffer(targetKey: data?.targetKey)
        } else if let conditions = try? container.decode([SDUICondition].self, forKey: .and) {
            self = .and(conditions)
        } else if let conditions = try? container.decode([SDUICondition].self, forKey: .or) {
            self = .or(conditions)
        } else if let condition = try? container.decode(SDUICondition.self, forKey: .not) {
            self = .not(condition)
        } else if let data = try? container.decode(EqualsData.self, forKey: .equals) {
            self = .equals(lhs: data.lhs, rhs: data.rhs)
        } else if let attribute = try? container.decode(SDUIOfferAttribute.self, forKey: .hasOfferAttribute) {
            self = .hasOfferAttribute(attribute)
        } else if let key = try? container.decode(String.self, forKey: .hasOfferProperty) {
            self = .hasOfferProperty(key)
        } else if container.contains(.hasInstructionSubtitle) {
            self = .hasInstructionSubtitle
        } else if container.contains(.hasInstructionImage) {
            self = .hasInstructionImage
        } else if container.contains(.isFirstOffer) {
            self = .isFirstOffer
        } else if container.contains(.isLastOffer) {
            self = .isLastOffer
        } else if container.contains(.isMiddleOffer) {
            self = .isMiddleOffer
        } else if let index = try? container.decode(Int.self, forKey: .offerIndexEquals) {
            self = .offerIndexEquals(index)
        } else if let data = try? container.decode(ListCountData.self, forKey: .listCountAtLeast) {
            try decoder.requireTriggerMount("listCountAtLeast")
            self = .listCountAtLeast(list: data.list, min: data.min)
        } else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown condition type"))
        }
    }
}

// MARK: - Main Element Enum

indirect enum SDUIElement {
    case text(SDUIText)
    case systemImage(SDUISystemImage)
    case asyncImage(SDUIAsyncImage)
    case asyncVideo(SDUIAsyncVideo)
    case appIcon(SDUIAppIcon)
    case button(SDUIButton)
    case vStack(SDUIStack)
    case hStack(SDUIStack)
    case zStack(SDUIStack)
    case spacer(SDUISpacer)
    case shape(SDUIShape)
    case gradient(SDUIGradient)
    case scrollView(SDUIScrollView)
    case forEach(SDUIForEach)
    case conditional(SDUIConditional)
    case group(SDUIGroup)
    case textField(SDUITextField)
    case toggle(SDUIToggle)
    case slideButton(SDUISlideButton)
    case compactPageIndicator(SDUICompactPageIndicator)
    case confetti(SDUIConfetti)
    case progress(SDUIProgress)
    case marquee(SDUIMarquee)
    /// A server-driven 3D scene (scene-v1) with its 2D `fallback`.
    case scene(SDUIScene)
    case empty
    
    // Convenience initializers
    static func text(_ text: String, font: SDUIFont? = nil, color: SDUIColor? = nil, style: SDUIStyle? = nil) -> SDUIElement {
        .text(SDUIText(text: text, font: font, color: color, style: style))
    }
    
    static func dynamicText(binding: SDUITextBinding, font: SDUIFont? = nil, color: SDUIColor? = nil, style: SDUIStyle? = nil) -> SDUIElement {
        .text(SDUIText(text: "", font: font, color: color, style: style, textBinding: binding))
    }
}

// MARK: - SDUIElement Decodable

extension SDUIElement: Decodable {
    private enum CodingKeys: String, CodingKey {
        case text, systemImage, asyncImage, asyncVideo, appIcon, button
        case vStack, hStack, zStack
        case spacer, shape, gradient, scrollView
        case forEach, conditional, group, textField, toggle, slideButton
        case compactPageIndicator, confetti, empty
        case progress, marquee
        case scene
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        // OPTIMIZATION: First find which key exists, then decode only that type.
        // This avoids the stack overhead of try? decoding all types in sequence,
        // which was causing stack overflow on deeply nested JSON structures.
        
        if container.contains(.text) {
            self = .text(try container.decode(SDUIText.self, forKey: .text))
        } else if container.contains(.systemImage) {
            self = .systemImage(try container.decode(SDUISystemImage.self, forKey: .systemImage))
        } else if container.contains(.asyncImage) {
            self = .asyncImage(try container.decode(SDUIAsyncImage.self, forKey: .asyncImage))
        } else if container.contains(.asyncVideo) {
            self = .asyncVideo(try container.decode(SDUIAsyncVideo.self, forKey: .asyncVideo))
        } else if container.contains(.appIcon) {
            self = .appIcon(try container.decode(SDUIAppIcon.self, forKey: .appIcon))
        } else if container.contains(.button) {
            self = .button(try container.decode(SDUIButton.self, forKey: .button))
        } else if container.contains(.vStack) {
            self = .vStack(try container.decode(SDUIStack.self, forKey: .vStack))
        } else if container.contains(.hStack) {
            self = .hStack(try container.decode(SDUIStack.self, forKey: .hStack))
        } else if container.contains(.zStack) {
            self = .zStack(try container.decode(SDUIStack.self, forKey: .zStack))
        } else if container.contains(.spacer) {
            self = .spacer(try container.decode(SDUISpacer.self, forKey: .spacer))
        } else if container.contains(.shape) {
            self = .shape(try container.decode(SDUIShape.self, forKey: .shape))
        } else if container.contains(.gradient) {
            self = .gradient(try container.decode(SDUIGradient.self, forKey: .gradient))
        } else if container.contains(.scrollView) {
            self = .scrollView(try container.decode(SDUIScrollView.self, forKey: .scrollView))
        } else if container.contains(.forEach) {
            self = .forEach(try container.decode(SDUIForEach.self, forKey: .forEach))
        } else if container.contains(.conditional) {
            self = .conditional(try container.decode(SDUIConditional.self, forKey: .conditional).checkedPersistKeys())
        } else if container.contains(.group) {
            self = .group(try container.decode(SDUIGroup.self, forKey: .group))
        } else if container.contains(.textField) {
            self = .textField(try container.decode(SDUITextField.self, forKey: .textField))
        } else if container.contains(.toggle) {
            self = .toggle(try container.decode(SDUIToggle.self, forKey: .toggle))
        } else if container.contains(.slideButton) {
            self = .slideButton(try container.decode(SDUISlideButton.self, forKey: .slideButton))
        } else if container.contains(.compactPageIndicator) {
            // Tolerant of legacy `{"compactPageIndicator": true}` / `null` and
            // the new `{"compactPageIndicator": {"activeColor": {...}}}` form.
            let config = (try? container.decode(SDUICompactPageIndicator.self, forKey: .compactPageIndicator))
                ?? SDUICompactPageIndicator()
            self = .compactPageIndicator(config)
        } else if container.contains(.confetti) {
            // Tolerant of `{"confetti": {}}` / `null` — an empty payload is a
            // valid, fully-defaulted burst.
            let config = (try? container.decode(SDUIConfetti.self, forKey: .confetti))
                ?? SDUIConfetti()
            self = .confetti(config)
        } else if container.contains(.empty) {
            self = .empty
        } else if container.contains(.progress) {
            self = .progress(try container.decode(SDUIProgress.self, forKey: .progress))
        } else if container.contains(.marquee) {
            self = .marquee(try container.decode(SDUIMarquee.self, forKey: .marquee))
        } else if container.contains(.scene) {
            self = .scene(try container.decode(SDUIScene.self, forKey: .scene))
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unknown SDUIElement type. Available keys: \(container.allKeys.map { $0.stringValue })"
                )
            )
        }
        // Any sheet element may carry a Lottie `animation`; the element stays its fallback (sdui-sheet-motion.md).
        // A trigger plays one on an asyncImage only, without offer pictures or a completion (vocabulary §3.9).
        if let kind = CodingKeys(stringValue: kindName),
           let props = try? container.nestedContainer(keyedBy: SDUIElementAnimationKey.self, forKey: kind) {
            if !decoder.isTriggerMount, let animation = try props.decodeIfPresent(SDUIElementAnimation.self, forKey: .animation) {
                self = withAnimation(animation)
            } else if decoder.isTriggerMount, let animation = props.decodeTriggerAnimation(element: kindName) {
                self = withAnimation(animation)
            }
        }
        // `after` and `persistKey` sit beside the element's own properties too (sheet motion, layer 3).
        // A scene's `persistKey` is its own (the live host it keeps), so a scene takes none of these.
        if !decoder.isTriggerMount, kindName != "scene", let kind = CodingKeys(stringValue: kindName),
           let props = try? container.nestedContainer(keyedBy: SDUIFlowElementKey.self, forKey: kind) {
            self = withFlowKeys(props)
        }
    }
}

extension SDUIElement {
    /// A stack's authored `elementId`, for a scene's `handOff` target (§10).
    var handOffTargetId: String? {
        switch self {
        case .vStack(let s), .hStack(let s), .zStack(let s): s.elementId?.value
        default: nil
        }
    }
}
