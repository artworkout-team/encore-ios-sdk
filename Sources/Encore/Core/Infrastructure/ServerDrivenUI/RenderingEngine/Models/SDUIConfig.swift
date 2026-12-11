//
//  SDUIConfig.swift
//  Encore
//
//  SDUI configuration root and presentation style
//

import Foundation

// MARK: - Presentation Style

/// Presentation style for the offer sheet
enum SDUIPresentationStyle: String, Decodable {
    case sheet = "sheet"
    case fullScreenCover = "fullScreenCover"
    
    /// Default presentation style if not specified
    static var `default`: SDUIPresentationStyle { .sheet }
}

/// What a full-screen variant's `safeAreaPadding` insets by: the device's real insets, or SwiftUI's default margin.
enum SDUISafeAreaInsets: String, Decodable {
    case legacy
    case device
}

// MARK: - Offer Link Presentation

/// How the offer-claim destination link is opened when the user taps "Claim".
/// Server-driven so it can be flipped remotely without an SDK update.
///
/// - `inAppSheet`: `SFSafariViewController` as a 0.95 `.sheet`. The default
///   when the field is absent, so control variants keep the old claim UX.
/// - `inAppBrowser`: `SFSafariViewController` as a `.fullScreenCover`.
/// - `external`: the system browser via `UIApplication.shared.open`.
/// - `inAppPreload`: a native claim screen on the tap, then a WKWebView loaded
///   behind it after the transaction starts (2.3.0+).
/// - `unrecognized`: a value this build does not know. Plays as `.default`
///   instead of throwing, which would drop the whole template.
enum SDUIOfferLinkPresentation: String, Decodable {
    case external = "external"
    case inAppBrowser = "inAppBrowser"
    case inAppSheet = "inAppSheet"
    case inAppPreload = "inAppPreload"
    /// Never on the wire; `SDUIValidationTests` fails a variant that decodes to it.
    case unrecognized = "__unrecognized__"

    /// Preserve the pre-redesign behavior when the field is unset: the old
    /// in-app Safari `.sheet` (0.95 detent + drag indicator).
    static var `default`: SDUIOfferLinkPresentation { .inAppSheet }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SDUIOfferLinkPresentation(rawValue: raw).flatMap { $0 == .unrecognized ? nil : $0 } ?? .unrecognized
    }

    /// The presentation this build actually runs.
    var resolved: SDUIOfferLinkPresentation {
        self == .unrecognized ? .default : self
    }
}

// MARK: - Config Root

struct SDUIConfig: Decodable {
    let version: String
    let root: SDUIElement
    var presentationStyle: SDUIPresentationStyle?
    var presentationDetents: [CGFloat]?
    var cornerRadius: CGFloat?
    var showDragIndicator: Bool?

    /// How the offer-claim destination link is opened. Server-driven, so a
    /// remote config value flips behavior with no app update. `nil` →
    /// `SDUIOfferLinkPresentation.default` (`.inAppSheet` — the old 0.95 in-app
    /// Safari sheet), so absent-field variants keep the pre-redesign behavior.
    var offerLinkPresentation: SDUIOfferLinkPresentation?

    /// The state whose entry starts loading the selected offer's link in the hidden
    /// `inAppPreload` web view, before the Continue tap (2.4.0+). Ignored for any other
    /// presentation; a non-string value decodes as absent rather than dropping the template.
    var preloadOfferLinkOnState: SDUILenientString?

    // NEW: State machine configuration
    /// Starting state for the UI (default: "default")
    var initialState: String?
    
    /// Initial key-value pairs for the values dictionary
    var initialValues: [String: String]?
    
    /// If true, pre-populate the `selectedOfferId` / `selectedAdvertiserName`
    /// / `selectedOfferLogoUrl` / `selectedOfferDescription` context values
    /// from the first offer before first render. Lets templates like
    /// `${selectedAdvertiserName}` resolve immediately without requiring the
    /// user to tap a card first.
    ///
    /// Backward-compat alias for `initialSelection: "first"`. When both are
    /// set, `initialSelection` wins.
    var autoSelectFirstOffer: Bool?

    /// Which offer to pre-select and scroll to on first render. One of
    /// `"first"`, `"middle"`, `"last"`, or an integer index. On init this
    /// writes the selection values for that offer (so `${selectedAdvertiserName}`
    /// etc. resolve) AND sets `currentIndex` so the carousel centers it.
    /// `"middle"` resolves to `offers[count / 2]`. Operates in DISPLAY space —
    /// i.e. over the list AFTER `offerDisplayOrder` is applied.
    var initialSelection: SDUIInitialSelection?

    /// Reorders how offers are DISPLAYED in the carousel, independent of the
    /// order the backend returned them. An array of ORIGINAL offer indices:
    /// the displayed list = `offers[idx]` for each valid, unique `idx` (skipping
    /// out-of-range/duplicate indices), then every remaining original offer
    /// appended in original order. Absent/empty → original order.
    ///
    /// Example: original `[o0,o1,o2,o3,o4]`, `offerDisplayOrder: [2,0,1]` →
    /// displayed `[o2,o0,o1,o3,o4]`. Combine with `initialSelection` (display
    /// space) to center a specific offer with chosen neighbors.
    var offerDisplayOrder: [Int]?

    /// Text lookup maps: mapName -> valueKey -> text template
    /// Example: { "answerTitles": { "expensive": "Don't pay yet. Get ${value} ${unit}" } }
    var textMaps: [String: [String: String]]?
    
    /// State-specific presentation detents
    /// Example: { "question": [0.5], "offers": [0.57, 0.95] }
    var stateDetents: [String: [CGFloat]]?
    
    /// State-specific actions that fire on state entry
    /// Example: { "iap": { "onEnter": { "type": "triggerIAP", "onSuccessState": "thankYou" } } }
    var stateActions: [String: SDUIStateActions]?

    /// Whether the SDUI content tree is inset by the device safe area by
    /// default (status bar / Dynamic Island / home indicator). Default `true`.
    /// Backgrounds that explicitly set `style.ignoresSafeArea = true` still
    /// extend edge-to-edge — the padding is applied at the content root, and
    /// per-element `ignoresSafeArea` breaks back out of it. Set `false` for
    /// layouts that manage their own insets.
    var respectsSafeArea: Bool?

    /// `device` insets a full-screen variant's `safeAreaPadding` by the real device insets. Absent, `legacy` or an
    /// unknown value keeps the default margin (a scene variant uses the device's either way), so hand padding holds.
    var safeAreaInsets: SDUISafeAreaInsets?

    /// A landscape column that floats inside the window, with all four corners rounded. Absent keeps the
    /// column at its default height, at the bottom for a sheet. Portrait ignores it.
    var landscapeColumn: SDUILandscapeColumn?

    // MARK: - IAP-First Flow
    
    /// If true, trigger IAP immediately before showing any UI.
    /// On success, present the offer sheet with `initialState`.
    /// On cancel, dismiss without showing anything.
    var triggerIAPFirst: Bool?

    /// The fonts this variant hosts (amendment 5), with every id its texts name that cannot draw (`misses`).
    var assetFonts: SDUIAssetFonts = .empty
}

extension SDUIConfig {
    private enum CodingKeys: String, CodingKey {
        case version, root, presentationStyle, presentationDetents, cornerRadius, showDragIndicator, offerLinkPresentation
        case preloadOfferLinkOnState, initialState, initialValues, autoSelectFirstOffer, initialSelection, offerDisplayOrder
        case textMaps, stateDetents, stateActions, respectsSafeArea, safeAreaInsets, landscapeColumn, triggerIAPFirst, fonts
    }

    /// As the synthesized decoder, then a `persistKey` is checked across each state's whole screen.
    /// `fonts` decodes leniently, and only a sheet reads it.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(String.self, forKey: .version)
        initialState = try c.decodeIfPresent(String.self, forKey: .initialState)
        // `fonts` first: the root decodes inside them, so an `asset:` family resolves to its declared file.
        let declared = (try? c.decodeIfPresent(SDUIAssetFonts.self, forKey: .fonts)) ?? nil
        let decoded = try SDUIAssetFontScope.decoding(declared ?? .empty) { try c.decode(SDUIElement.self, forKey: .root) }
        root = decoded.value.checkedScreenKeys(initialState: initialState ?? "default")
        assetFonts = decoded.fonts.notingSceneFaceFamilies(in: root)
        // Into the disk cache as soon as the variant is known; only a scene's load gate publishes a face.
        if !assetFonts.usable.isEmpty, root.containsScene { SDUIAssetFontLoader.shared.prefetch(assetFonts) }
        presentationStyle = try c.decodeIfPresent(SDUIPresentationStyle.self, forKey: .presentationStyle)
        presentationDetents = try c.decodeIfPresent([CGFloat].self, forKey: .presentationDetents)
        cornerRadius = try c.decodeIfPresent(CGFloat.self, forKey: .cornerRadius)
        showDragIndicator = try c.decodeIfPresent(Bool.self, forKey: .showDragIndicator)
        offerLinkPresentation = try c.decodeIfPresent(SDUIOfferLinkPresentation.self, forKey: .offerLinkPresentation)
        preloadOfferLinkOnState = try c.decodeIfPresent(SDUILenientString.self, forKey: .preloadOfferLinkOnState)
        initialValues = try c.decodeIfPresent([String: String].self, forKey: .initialValues)
        autoSelectFirstOffer = try c.decodeIfPresent(Bool.self, forKey: .autoSelectFirstOffer)
        initialSelection = try c.decodeIfPresent(SDUIInitialSelection.self, forKey: .initialSelection)
        offerDisplayOrder = try c.decodeIfPresent([Int].self, forKey: .offerDisplayOrder)
        textMaps = try c.decodeIfPresent([String: [String: String]].self, forKey: .textMaps)
        stateDetents = try c.decodeIfPresent([String: [CGFloat]].self, forKey: .stateDetents)
        stateActions = try c.decodeIfPresent([String: SDUIStateActions].self, forKey: .stateActions)
        respectsSafeArea = try c.decodeIfPresent(Bool.self, forKey: .respectsSafeArea)
        safeAreaInsets = (try? c.decodeIfPresent(SDUISafeAreaInsets.self, forKey: .safeAreaInsets)) ?? nil
        landscapeColumn = try c.decodeIfPresent(SDUILandscapeColumn.self, forKey: .landscapeColumn)
        triggerIAPFirst = try c.decodeIfPresent(Bool.self, forKey: .triggerIAPFirst)
    }

    /// Whether a full-screen sheet's `safeAreaPadding` insets by the device: a scene always does, others opt in.
    var insetsFullScreenByDevice: Bool {
        presentationStyle == .fullScreenCover && respectsSafeArea != false && (root.containsScene || safeAreaInsets == .device)
    }
}

// MARK: - Landscape Column

/// How a floating landscape column sits in its window, in window points. Decodes leniently: a malformed field reads
/// as absent, and a value that is not an object reads as no column, so a typo never drops the whole template.
struct SDUILandscapeColumn: Decodable, Equatable {
    /// The space above and below the column, clamped to 0 through a quarter of the window height.
    var inset: CGFloat?
    /// The radius of all four corners; 0 when absent, so the root `cornerRadius` does not apply.
    var cornerRadius: CGFloat?
    /// The dim over the app around the column, 0 (transparent) through 1; the default dim when absent.
    var dimOpacity: Double?

    init(inset: CGFloat? = nil, cornerRadius: CGFloat? = nil, dimOpacity: Double? = nil) {
        self.inset = inset
        self.cornerRadius = cornerRadius
        self.dimOpacity = dimOpacity
    }

    private enum CodingKeys: String, CodingKey { case inset, cornerRadius, dimOpacity }

    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        inset = (try? c?.decodeIfPresent(CGFloat.self, forKey: .inset)) ?? nil
        cornerRadius = (try? c?.decodeIfPresent(CGFloat.self, forKey: .cornerRadius)) ?? nil
        dimOpacity = (try? c?.decodeIfPresent(Double.self, forKey: .dimOpacity)) ?? nil
    }

    /// Nil when no field decoded, so `true`, `{}` or all-malformed fields draw the default column.
    var resolved: SDUILandscapeColumn? {
        inset == nil && cornerRadius == nil && dimOpacity == nil ? nil : self
    }
}

// MARK: - Lenient String

/// A string field that decodes any other JSON type as absent, so a malformed
/// optional key costs that feature only, never the whole template.
struct SDUILenientString: Decodable, Equatable {
    let value: String?

    init(_ value: String?) { self.value = value }

    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(String.self)
    }
}

// MARK: - Initial Selection

/// Which offer to pre-select on first render. Decodes from either a keyword
/// string (`"first"` / `"middle"` / `"last"`) or an integer index.
enum SDUIInitialSelection: Decodable {
    case first
    case middle
    case last
    case index(Int)

    /// Resolves to a concrete offer index, clamped to a valid range. Returns
    /// nil when there are no offers.
    func resolvedIndex(offerCount: Int) -> Int? {
        guard offerCount > 0 else { return nil }
        switch self {
        case .first: return 0
        case .middle: return offerCount / 2
        case .last: return offerCount - 1
        case .index(let i): return max(0, min(i, offerCount - 1))
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intValue = try? container.decode(Int.self) {
            self = .index(intValue)
        } else if let stringValue = try? container.decode(String.self) {
            switch stringValue {
            case "first": self = .first
            case "middle": self = .middle
            case "last": self = .last
            default:
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "initialSelection must be 'first', 'middle', 'last', or an integer")
            }
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "initialSelection must be a string keyword or integer index")
        }
    }
}

// MARK: - State Actions

/// Actions that can be triggered for a state
struct SDUIStateActions: Decodable {
    /// Action to execute when entering this state
    var onEnter: SDUIAction?
    /// False: no system gesture (swipe down, Android back) leaves the sheet while this state shows. Not a Bool is absent.
    var dismissible: Bool?

    private enum CodingKeys: String, CodingKey { case onEnter, dismissible }

    init(onEnter: SDUIAction? = nil, dismissible: Bool? = nil) {
        self.onEnter = onEnter
        self.dismissible = dismissible
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        onEnter = try c.decodeIfPresent(SDUIAction.self, forKey: .onEnter)
        dismissible = try? c.decodeIfPresent(Bool.self, forKey: .dismissible)
    }
}

// MARK: - Action Lookup

extension SDUIConfig {
    /// Whether any button or state `onEnter` in this variant dispatches `type`.
    func containsAction(_ type: SDUIActionType) -> Bool {
        root.containsAction(type)
            || (stateActions?.values.contains { $0.onEnter?.type == type } ?? false)
    }

    /// Some element's `after` claims the offer; the runtime runs that only on an `external` variant.
    var containsTimedClaim: Bool { root.containsTimedClaim }

    /// The variant has a claim, and every one (a button's, an `after`'s, a state's `onEnter`) says where it goes when it can't run.
    var everyClaimRoutesFailure: Bool {
        var claims: [SDUIAction] = []
        root.collectClaims(into: &claims)
        claims += (stateActions ?? [:]).values.compactMap(\.onEnter).filter { $0.type == .claimOffer }
        return !claims.isEmpty && claims.allSatisfy { $0.onFailureState != nil }
    }

    /// A sheet's `trigger` or `dismissTrigger` is a dead button, so the variant validator fails it.
    var containsTriggerOnlyAction: Bool {
        containsAction(.trigger) || containsAction(.dismissTrigger)
    }

    /// The states that ask "Did you finish?": a `reportCompletion` button sits in
    /// that state's `stateEquals` branch. An `onEnter` never counts, since it fires
    /// with no tap. The prize is promised only in a variant that has one.
    var questionStates: Set<String> {
        var states = Set<String>()
        root.collectStates(firing: .reportCompletion, inState: nil, into: &states)
        return states
    }
}

extension SDUIElement {
    func containsAction(_ type: SDUIActionType) -> Bool {
        if ownAction?.type == type { return true }
        return children.contains { $0.containsAction(type) }
    }

    /// Whether a `scene` element is anywhere in this tree, every branch included.
    var containsScene: Bool {
        if case .scene = self { return true }
        return children.contains { $0.containsScene }
    }

    /// Every key a button selects an offer into (`selectOffer` / `setOfferIndex` and their `targetKey`).
    func collectSelectionKeys(into keys: inout Set<String>) {
        if let action = ownAction, action.type == .selectOffer || action.type == .setOfferIndex {
            keys.insert(action.targetKey ?? "selectedOfferId")
        }
        for child in children { child.collectSelectionKeys(into: &keys) }
    }

    /// Records the enclosing `stateEquals` state of every button firing `type`.
    func collectStates(firing type: SDUIActionType, inState state: String?, into states: inout Set<String>) {
        if ownAction?.type == type, let state { states.insert(state) }
        if case .conditional(let conditional) = self {
            if case .stateEquals(let named) = conditional.condition {
                conditional.ifTrue.collectStates(firing: type, inState: named, into: &states)
                conditional.ifFalse?.collectStates(firing: type, inState: state, into: &states)
                return
            }
        }
        for child in children {
            child.collectStates(firing: type, inState: state, into: &states)
        }
    }

    private var ownAction: SDUIAction? {
        switch self {
        case .button(let button): return button.action
        case .slideButton(let button): return button.action
        default: return nil
        }
    }

    /// This element or one inside it claims the offer from its `after` timer.
    var containsTimedClaim: Bool {
        style?.after?.action.type == .claimOffer || children.contains { $0.containsTimedClaim }
    }

    /// Every claim this element or one inside it fires, from a tap or its `after`.
    func collectClaims(into claims: inout [SDUIAction]) {
        claims += [ownAction, style?.after?.action].compactMap { $0 }.filter { $0.type == .claimOffer }
        for child in children { child.collectClaims(into: &claims) }
    }

    /// Every element rendered inside this one, including a style's overlay and
    /// background, which can hold buttons too.
    var children: [SDUIElement] {
        var result: [SDUIElement]
        switch self {
        case .button(let button): result = [button.content]
        case .vStack(let stack), .hStack(let stack), .zStack(let stack): result = stack.children
        case .scrollView(let scroll): result = [scroll.content]
        case .conditional(let conditional): result = [conditional.ifTrue] + (conditional.ifFalse.map { [$0] } ?? [])
        case .forEach(let forEach): result = [forEach.itemTemplate]
        case .group(let group): result = [group.content]
        case .toggle(let toggle): result = [toggle.label]
        case .marquee(let marquee): result = [marquee.content]
        case .asyncImage(let image): result = image.fallback.map { [$0] } ?? []
        default: result = []
        }
        if let style {
            result += [style.overlay, style.backgroundElement].compactMap { $0 }
        }
        // A `rotation3D.back` is drawn too, from the base style or any state (§21.11, N-i5).
        return result + rotation3DBacks
    }

    /// The `rotation3D.back` elements of this element's style, the base one and each state's, in key order.
    var rotation3DBacks: [SDUIElement] {
        guard let style else { return [] }
        return [style.rotation3D?.back].compactMap { $0 }
            + (style.stateStyles ?? [:]).sorted { $0.key < $1.key }.compactMap { $0.value.rotation3D?.back }
    }

    /// The element's own style, for the case that carries one. A frame binding every payload overflowed a Debug
    /// decode's stack, so each kind reads through its own small closure.
    var style: SDUIStyle? {
        func read<T: SDUIStyleHolder>(_ extract: (SDUIElement) -> T?) -> SDUIStyle? { extract(self)?.style }
        switch self {
        case .text: return read { if case .text(let e) = $0 { e } else { nil } }
        case .systemImage: return read { if case .systemImage(let e) = $0 { e } else { nil } }
        case .asyncImage: return read { if case .asyncImage(let e) = $0 { e } else { nil } }
        case .asyncVideo: return read { if case .asyncVideo(let e) = $0 { e } else { nil } }
        case .appIcon: return read { if case .appIcon(let e) = $0 { e } else { nil } }
        case .button: return read { if case .button(let e) = $0 { e } else { nil } }
        case .vStack, .hStack, .zStack: return read { if case .vStack(let e) = $0 { e } else if case .hStack(let e) = $0 { e } else if case .zStack(let e) = $0 { e } else { nil } }
        case .spacer: return read { if case .spacer(let e) = $0 { e } else { nil } }
        case .shape: return read { if case .shape(let e) = $0 { e } else { nil } }
        case .gradient: return read { if case .gradient(let e) = $0 { e } else { nil } }
        case .scrollView: return read { if case .scrollView(let e) = $0 { e } else { nil } }
        case .forEach: return read { if case .forEach(let e) = $0 { e } else { nil } }
        case .group: return read { if case .group(let e) = $0 { e } else { nil } }
        case .textField: return read { if case .textField(let e) = $0 { e } else { nil } }
        case .toggle: return read { if case .toggle(let e) = $0 { e } else { nil } }
        case .slideButton: return read { if case .slideButton(let e) = $0 { e } else { nil } }
        case .confetti: return read { if case .confetti(let e) = $0 { e } else { nil } }
        case .progress: return read { if case .progress(let e) = $0 { e } else { nil } }
        case .marquee: return read { if case .marquee(let e) = $0 { e } else { nil } }
        case .scene: return read { if case .scene(let e) = $0 { e } else { nil } }
        case .conditional, .compactPageIndicator, .empty: return nil
        }
    }
}
