//
//  SDUIContext.swift
//  Encore
//
//  Runtime context for Server-Driven UI - state management, data binding, analytics
//

import Combine
import SwiftUI

// MARK: - Context for Dynamic Data

class SDUIContext: ObservableObject {
    /// Declared, so the default getter never reflects over this class's fields.
    let objectWillChange = ObservableObjectPublisher()

    /// Offers in DISPLAY order. Starts as the backend-returned order; if the
    /// config specifies `offerDisplayOrder`, `initializeFromConfig` reorders
    /// this list (see `applyOfferDisplayOrder`). All downstream logic — forEach
    /// rows, page-dot count, `isSelectedOffer`, `currentIndex`/`initialSelection`,
    /// per-row `offerDominantColor`, scrollFade centeredness — reads this list,
    /// so it all operates in display space automatically. Selection actions
    /// carry the actual `Offer` object, so reordering never changes which
    /// underlying offer is claimed.
    ///
    /// Published because `promoteOffer` reorders it AT RUNTIME, after the
    /// first render. Before the promote existed this list only ever changed
    /// inside `initializeFromConfig`, which runs before anything is on screen,
    /// so nothing had to observe it.
    @DirectPublished private(set) var offers: [Offer] {
        didSet { writeOffersCount() }
    }
    @DirectPublished var currentIndex: Int?
    let offerContext: OfferContext
    var onAction: (SDUIAction, Offer?) -> Void
    /// `embedded` in offer rows, stamped on button taps, and no value or state event is sent; nil in the sheet.
    var surface: String?
    /// Offer rows only: a row's `selectOffer` tap, after the selection is written (D-8).
    var onOfferSelected: ((Offer) -> Void)?
    /// A completion or timer's `close` or `claimOffer`, so the sheet knows no tap fired it. Nil: `onAction`.
    var onFlowAction: ((SDUIAction, Offer?) -> Void)?
    /// True while the host's last claim is still starting: a timer's claim then neither claims nor routes.
    var isClaimInFlight: () -> Bool = { false }
    /// A mounted scene failed and now holds its last frame (amendment 1, `stage: mounted`): the analytics reason.
    var onSceneHeld: ((String, SceneModel) -> Void)?
    /// A scene play ended (`sdk_scene_session`).
    var onSceneSessionEnd: ((SceneSessionSummary) -> Void)?
    /// An offer became viewable. The offer travels by identity and the index is
    /// its DISPLAY position, so a variant using `offerDisplayOrder` cannot report
    /// one offer's impression against another offer's row.
    ///
    /// Stateless and repeatable: it fires again whenever layout moves the
    /// element back across the threshold, so the dedup ledger lives in the
    /// consumer.
    var onOfferVisible: ((Offer, Int, SDUIImpressionSource) -> Void)?
    
    // Generic state machine
    @DirectPublished var currentState: String = "default"
    @DirectPublished var values: [String: String] = [:]

    /// Per-offer rewordings of `values` (offer id → key → value), e.g. an offer's own
    /// prize for `publisherRewardTitle`; nil removes the key for that row. Applied only
    /// inside that offer's `forEach` row, and set only while the sheet shows the promise.
    @DirectPublished var offerValues: [String: [String: String?]] = [:]
    
    // Text lookup maps from config (mapName -> valueKey -> text)
    var textMaps: [String: [String: String]] = [:]
    
    // State-specific presentation detents
    var stateDetents: [String: [CGFloat]] = [:]
    var defaultDetents: [CGFloat]?
    
    // State-specific actions (onEnter, etc.)
    var stateActions: [String: SDUIStateActions] = [:]

    /// The variant opens offers in the external browser, the only place a timer may claim into.
    private(set) var allowsTimedClaim = false
    /// Every claim in the variant routes a claim that can't run to an `onFailureState`, so claims off don't lift a hold.
    private(set) var routesClaimFailures = false

    /// False while the current state says no system gesture may leave the sheet.
    var isCurrentStateDismissible: Bool { stateActions[currentState]?.dismissible != false || isHeldWithoutClaim }

    /// When false, claimOffer buttons are disabled and grayed out
    @DirectPublished var isClaimEnabled: Bool = true

    /// A claim on the current screen failed to start; cleared when the screen changes.
    @DirectPublished private(set) var claimStartFailed = false

    /// A held screen whose claim can't run lets the user leave, so it never traps them. The fallback for a variant
    /// that doesn't route claim failures: claims off (unless it does), or a start that failed with nowhere to go.
    var isHeldWithoutClaim: Bool {
        stateActions[currentState]?.dismissible == false && ((!isClaimEnabled && !routesClaimFailures) || claimStartFailed)
    }

    /// A claim button that does nothing: claims are off and it has no `onFailureState` to go to instead.
    func claimBlocked(_ action: SDUIAction) -> Bool {
        action.type == .claimOffer && !isClaimEnabled && action.onFailureState == nil
    }

    /// A claim failed to start; it releases the hold only if the screen it started on (`onTransition`) still shows.
    func claimDidNotStart(onTransition: Int? = nil) {
        if onTransition == nil || onTransition == stateTransitionCount { claimStartFailed = true }
    }

    /// A promised "Yes" is waiting for the server's answer. Until it settles only
    /// `close` runs, so no second claim or navigation can overtake the claim it answers.
    @DirectPublished var isAwaitingAnswer = false
    /// Scenes on screen now; a full-screen sheet draws the SDK's own close while any is.
    @DirectPublished private(set) var mountedScenes = 0

    /// The 2D elements a mounted scene's `handOff`s fly cards into (§10): their frames and their held opacity.
    let handOffTargets = SDUIHandOffTargets()

    func sceneDidMount() { mountedScenes += 1 }
    func sceneDidUnmount() { mountedScenes = max(0, mountedScenes - 1) }

    /// Served `close` buttons on screen now; while any is, the SDK's scene close stays hidden.
    @DirectPublished private(set) var servedCloses = 0

    func servedCloseDidMount() { servedCloses += 1 }
    func servedCloseDidUnmount() { servedCloses = max(0, servedCloses - 1) }

    /// A swipe down from the top edge of a scene on a full-screen sheet: the sheet dismisses as a swipe would.
    var onSceneExitSwipe: (() -> Void)?

    /// A scene's exit swipe: closes the sheet unless the current state holds it.
    func sceneExitSwipe() { systemDismiss { onSceneExitSwipe?() } }

    /// Runs a gesture's close (scene swipe, landscape scrim tap) unless the current state holds the sheet.
    func systemDismiss(_ close: () -> Void) {
        guard isCurrentStateDismissible else { return }
        close()
    }

    // MARK: - Trigger mount (always empty in a sheet)

    /// Host time keys (ClaimReminder's `start` and `deadline`, GiftsButton's `dayEnd`) for countdown text and progress.
    @DirectPublished var triggerTimes: [String: Date] = [:]
    /// Host lists for `forEach` with `dataSource: hostList`.
    @DirectPublished var hostLists: [String: [[String: String]]] = [:]
    /// The app's host progress (0...1) for `progress.value.host`; nil reads as 0.
    @DirectPublished var hostProgress: Double?
    /// Offscreen or backgrounded: marquees hold where they are (loops read the environment flag). A tap does not pause.
    @DirectPublished var motionPaused = false {
        didSet { if motionPaused != oldValue { flowPausedChanged() } }
    }
    /// The sheet's root, for the branches a `setState` removes and adds (sheet motion, layer 3).
    private(set) var rootElement: SDUIElement?
    /// The variant's hosted fonts (amendment 5), for its scene card faces.
    private(set) var assetFonts: SDUIAssetFonts = .empty
    /// Every key this sheet selects an offer into, including custom `targetKey`s; a scene's emit may not write one.
    private(set) var selectionKeys: Set<String> = []
    /// The `setState` motion running now, nil when the screens are still.
    @DirectPublished private(set) var stateTransition: SDUIStateTransition?
    /// What elements with a `persistKey` keep across the two branches of a `setState`.
    let persisted = SDUIPersistRegistry()
    /// One sink per sheet, so the environment value stays the same object across renders.
    private(set) lazy var flowActions = SDUIFlowActionSink(context: self)
    private var transitionTimer: Task<Void, Never>?
    /// Test seam: Reduce Motion, read when a `setState` decides on motion.
    var reduceMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }
    /// The clock ticking nodes align to. Replaceable in tests.
    var triggerClock: () -> Date = Date.init

    func allowsAction(_ type: SDUIActionType) -> Bool { !isAwaitingAnswer || type == .close }

    // MARK: - Variant Tracking
    
    /// The assigned SDUI variant ID
    var variantId: String?
    
    /// The presentation ID for this session
    var presentationId: String?

    /// Publisher placement that opened this sheet. Stamped on every SDUI event
    /// so in-sheet interactions slice by placement like the offer events do.
    var placementId: String?
    
    /// Timestamp when the current state was entered (for state transition timing)
    private var stateEnteredAt: Date = Date()
    
    /// Count of state transitions in this session
    private(set) var stateTransitionCount: Int = 0
    
    /// Count of offers claimed in this session
    private(set) var offersClaimed: Int = 0
    
    /// The session's SDK strings: the snapshot its `OfferContext` took.
    var strings: SDKStrings

    /// Returns the variant context for analytics events
    var variantContext: SDUIVariantContext {
        SDUIVariantContext(
            variantId: variantId,
            useCase: offerContext.useCase,
            placementId: placementId
        )
    }
    
    init(
        offers: [Offer],
        currentIndex: Int? = 0,
        offerContext: OfferContext,
        onAction: @escaping (SDUIAction, Offer?) -> Void
    ) {
        self.offers = offers
        self.currentIndex = currentIndex
        self.offerContext = offerContext
        self.strings = offerContext.strings
        self.onAction = onAction
        writeOffersCount()
    }

    /// `offersCount` (every offer served to the variant, before any scene or category limit) and `offersCountPlural`, so a
    /// text map can say "14 gifts inside". Kept in step with the list as it loads, reorders or drops an offer.
    private func writeOffersCount() {
        let count = String(offers.count)
        if values["offersCount"] != count { values["offersCount"] = count }
        let plural = Self.offersCountPlural(offers.count, servedLocale: offerContext.servedLocale)
        if values["offersCountPlural"] != plural { values["offersCountPlural"] = plural }
    }

    /// The served copy's languages whose plural rule, for a whole count from 1 to 999,999, is exactly `one` for 1 and
    /// `other` otherwise (CLDR). The same list on every platform.
    static let offersCountPluralLanguages: Set<String> = ["en", "de", "nl", "sv", "da", "nb", "no", "fi", "it", "es", "ca", "pt", "fr"]

    /// `one` or `other` in those languages; nil in any other (or with no served locale), so a text map keyed on it
    /// misses and the copy without a number shows: never wrong grammar.
    static func offersCountPlural(_ count: Int, servedLocale: String?) -> String? {
        guard (1..<1_000_000).contains(count),
              let language = servedLocale?.split(whereSeparator: { $0 == "-" || $0 == "_" }).first?.lowercased(),
              offersCountPluralLanguages.contains(language) else { return nil }
        return count == 1 ? "one" : "other"
    }
    
    /// Initialize state machine from config
    /// - Parameter config: The SDUI configuration to initialize from
    /// - Returns: The onEnter action for the initial state, if any
    @discardableResult
    func initializeFromConfig(_ config: SDUIConfig) -> SDUIAction? {
        rootElement = config.root
        assetFonts = config.assetFonts
        var keys: Set<String> = []
        config.root.collectSelectionKeys(into: &keys)
        for onEnter in (config.stateActions ?? [:]).values.compactMap(\.onEnter)
        where onEnter.type == .selectOffer || onEnter.type == .setOfferIndex {
            keys.insert(onEnter.targetKey ?? "selectedOfferId")
        }
        selectionKeys = keys
        // A screen change running from an earlier config ends: whatever comes back draws as it is.
        endTransition()
        persisted.clear()
        if let initialState = config.initialState {
            self.currentState = initialState
        }
        if let initialValues = config.initialValues {
            self.values = initialValues
        }
        writeOffersCount()
        // Reorder the displayed offers per the variant BEFORE resolving
        // selection/centering, so `initialSelection` and `currentIndex` are
        // display-space indices over the reordered list.
        if let order = config.offerDisplayOrder {
            self.offers = Self.applyOfferDisplayOrder(order, to: self.offers)
        }
        // Pre-populate selection values + center the chosen offer so templates
        // like ${selectedAdvertiserName} resolve on first render without
        // requiring a user tap, and the carousel opens on the right card.
        // Skips analytics — this is system setup, not a user action.
        // `initialSelection` wins over the legacy `autoSelectFirstOffer`
        // (which is equivalent to `initialSelection: "first"`).
        let selection: SDUIInitialSelection? = config.initialSelection
            ?? (config.autoSelectFirstOffer == true ? .first : nil)
        if let selection,
           let index = selection.resolvedIndex(offerCount: offers.count) {
            writeSelectionValues(for: offers[index], primaryKey: "selectedOfferId")
            self.currentIndex = index
        }
        if let textMaps = config.textMaps {
            self.textMaps = textMaps
        }
        if let stateDetents = config.stateDetents {
            self.stateDetents = stateDetents
        }
        if let stateActions = config.stateActions {
            self.stateActions = stateActions
        }
        self.defaultDetents = config.presentationDetents
        allowsTimedClaim = config.offerLinkPresentation?.resolved == .external
        routesClaimFailures = config.everyClaimRoutesFailure
        self.stateEnteredAt = Date()
        
        // Return onEnter action for initial state if it exists
        return stateActions[currentState]?.onEnter
    }
    
    /// Reorders `offers` into display order from a list of ORIGINAL indices.
    ///
    /// The result is: `offers[idx]` for each valid, not-yet-used `idx` in
    /// `order` (out-of-range and duplicate indices are skipped), followed by
    /// every remaining original offer that wasn't listed, in original order.
    /// An empty/all-invalid `order` returns the original list unchanged.
    /// Never drops a real offer and never crashes on bad indices.
    ///
    /// Example: offers `[o0,o1,o2,o3,o4]`, order `[2,0,1]` → `[o2,o0,o1,o3,o4]`.
    static func applyOfferDisplayOrder(_ order: [Int], to offers: [Offer]) -> [Offer] {
        guard !order.isEmpty else { return offers }
        var used = Set<Int>()
        var result: [Offer] = []
        result.reserveCapacity(offers.count)
        for idx in order where offers.indices.contains(idx) && !used.contains(idx) {
            used.insert(idx)
            result.append(offers[idx])
        }
        // Append every offer not explicitly placed, preserving original order.
        for (idx, offer) in offers.enumerated() where !used.contains(idx) {
            result.append(offer)
        }
        return result
    }

    /// Set variant metadata from config manager
    func setVariantMetadata(variantId: String?, presentationId: String?, placementId: String?) {
        self.variantId = variantId
        self.presentationId = presentationId
        self.placementId = placementId
    }
    
    /// Get detents for the current state, falling back to default detents
    func currentDetents() -> [CGFloat]? {
        return stateDetents[currentState] ?? defaultDetents
    }
    
    /// Display position of the committed selection, if it is still in the list.
    var selectedOfferIndex: Int? {
        guard let id = values["selectedOfferId"] else { return nil }
        return offers.firstIndex { $0.id == id }
    }

    /// The offer the user has committed to, resolved by `selectedOfferId`
    /// against the display list.
    ///
    /// This is the durable half of the selection: it lives in `values`, so it
    /// survives scrolling, state transitions and view teardown. `currentIndex`
    /// does not.
    var selectedOffer: Offer? {
        selectedOfferIndex.map { offers[$0] }
    }

    /// The card the carousel is resting on, for everything that renders
    /// "which card is in focus": the scroll position binding, the coverflow
    /// zIndex, the page indicator, `isCurrentPage`.
    ///
    /// Live scroll position first, committed selection second. `currentIndex`
    /// is only meaningful while a carousel is mounted and has told us where it
    /// settled; re-entering a state remounts it with no position, and the raw
    /// `currentIndex ?? 0` those call sites used meant the carousel silently
    /// rewound to the first card while the highlight and the CTA still named
    /// the offer the user had picked. Falling back to the selection makes the
    /// carousel open ON that offer instead — the screen agrees with itself on
    /// entry rather than after the first scroll.
    var focusedIndex: Int? {
        currentIndex ?? selectedOfferIndex
    }

    /// The offer every offer-scoped binding and every action resolves against
    /// outside a `forEach` row.
    ///
    /// **Selection first, scroll position second.** `currentIndex` is owned by
    /// SwiftUI's `.scrollPosition(id:)` binding, which reports `nil` whenever
    /// the bound scroll view has no resolvable target — so it is a rendering
    /// artifact, not a record of what the user picked. Reading it first is what
    /// left `offerPerk`/`offerLogoImage` blank on the congrats screen and made
    /// the claim button inert after `congrats → browseOffers → congrats`: the
    /// index had been cleared, `currentOffer` went nil, and every downstream
    /// read resolved against nothing. The index fallback is kept for variants
    /// that never write a selection at all (no `initialSelection`, no
    /// `selectOffer`), where the centred card is genuinely the only signal.
    var currentOffer: Offer? {
        if let selectedOffer { return selectedOffer }
        guard let index = currentIndex, offers.indices.contains(index) else { return nil }
        return offers[index]
    }

    /// `selectedOffer` as it will be once `values` holds these, for a `@Published` subscriber,
    /// which hears the new value before the property has it.
    func selectedOffer(values: [String: String]) -> Offer? {
        values["selectedOfferId"].flatMap { id in offers.first { $0.id == id } }
    }

    func resolveText(_ binding: SDUITextBinding) -> String {
        switch binding {
        case .offerAdvertiserName:
            return currentOffer?.advertiserName ?? ""
        case .offerDescription:
            return currentOffer?.creativeAdvertiserDescription ?? ""
        case .offerPerk:
            return currentOffer?.perk ?? ""
        case .offerCtaText:
            return strings.offerCta(currentOffer)
        case .offerQuickInstructions:
            return currentOffer?.displayQuickInstructions ?? ""
        case .offerNewPrice:
            return currentOffer?.newPrice ?? ""
        case .offerOldPrice:
            return currentOffer?.oldPrice ?? ""
        case .titleText:
            return offerContext.titleText ?? strings[.fallbackHeadline]
        case .accentTitleText:
            return offerContext.accentTitleText ?? strings[.fallbackHeadlineAccent]
        case .subtitleText:
            return offerContext.subtitleText ?? strings[.fallbackSubheadline]
        case .categoryName:
            // Only a `categories` forEach knows it; the renderer answers there.
            return ""
        case .instructionTitle, .instructionSubtitle, .instructionCtaText, .instructionNumber:
            // Only an `instructions` forEach knows the step, same as above.
            return ""
        }
    }
    
    func resolveCreativeUrl(_ binding: SDUICreativeBinding, for offer: Offer? = nil) -> String? {
        let targetOffer = offer ?? currentOffer
        switch binding {
        case .offerPrimaryCreative:
            return targetOffer?.displayPrimaryImageUrl
        case .offerLogoImage:
            return targetOffer?.displayLogoUrl
        case .offerHeroImage:
            return targetOffer?.displayHeroImageUrl
        case .instructionImage:
            // Only an `instructions` forEach knows the step; the renderer answers there.
            return nil
        }
    }
    
    /// Creates a TemplateText that resolves `${variableName}` placeholders.
    /// All properties on `offerContext` (RemoteConfig + IAPContext) are available as placeholders.
    ///
    /// Examples:
    /// - `"Get ${trialValue} ${trialUnit} of ${appName}"` → "Get 1 month of Tinder Plus"
    /// - `"Get ${trialValue} ${trialUnit} of ${appName}"` → "Get 1 month of Tinder Plus" (using aliases)
    /// - `"${accentTitleText}"` → " for free"
    /// - `"Subscribe - ${subscriptionPrice}/month"` → "Subscribe - $4.99/month" (from IAP product info)
    /// - `"Try ${trialDuration} free"` → "Try 7 days free" (from IAP free trial offer)
    /// - `"Get ${trialValue} ${trialUnit} free trial"` → "Get 7 days free trial" (IAP trial overrides native config)
    ///
    /// Note: When IAP has a free trial, `${value}` and `${unit}` use the trial duration from StoreKit,
    /// overriding any native entitlement configuration. If no IAP trial exists, they fall back to
    /// native entitlement values.
    func templateText(_ text: String) -> TemplateText {
        TemplateText(text, context: offerContext)
    }
    
    /// Resolves template placeholders in the given text.
    ///
    /// Resolution order: `offerContext.allVariables` first (remote config +
    /// IAP data), then falls back to `context.values` (state machine values
    /// like `selectedAdvertiserName`). This lets variant authors write
    /// `${selectedAdvertiserName}` in bottom-copy text and have it update
    /// dynamically when the user taps a different offer card.
    ///
    /// `row` is the `forEach` row offer, nil outside a row: its `offerValues` apply on top.
    func resolveTemplateText(_ text: String, row: Offer? = nil) -> String {
        let firstPass = templateText(text).resolved
        // Most templates resolve fully on the first pass; bail before a
        // second O(|values|) scan unless ${...} tokens actually remain.
        guard firstPass.contains("${") else { return firstPass }

        var result = firstPass
        for (key, value) in textValues(row: row) {
            result = result.replacingOccurrences(of: "${\(key)}", with: value)
        }
        return result
    }
    
    /// `values`, with `row`'s own values over them (nil removes one).
    func textValues(row: Offer?) -> [String: String] {
        guard let row, let scoped = offerValues[row.id], !scoped.isEmpty else { return values }
        var merged = values
        for (key, value) in scoped { merged[key] = value }
        return merged
    }

    // MARK: - State Machine Methods
    
    /// Resolve text from a text map based on a stored value
    /// - Parameters:
    ///   - mapKey: The name of the text map to use (e.g., "answerTitles")
    ///   - valueKey: The key in the values dictionary to look up (defaults to mapKey if not specified)
    ///   - row: The `forEach` row offer, whose rewordings apply to both the lookup and the text
    /// - Returns: The resolved text with template placeholders substituted, or nil if not found
    func resolveTextMap(mapKey: String, valueKey: String? = nil, row: Offer? = nil) -> String? {
        let lookupKey = valueKey ?? mapKey
        guard let storedValue = textValues(row: row)[lookupKey],
              let map = textMaps[mapKey],
              let text = map[storedValue] else {
            return nil
        }
        return resolveTemplateText(text, row: row)
    }
    
    /// Moves to `newState` and tracks it; `transition` animates the screens that change. Returns its `onEnter`.
    @discardableResult
    func setState(_ newState: String, transition spec: SDUIStateTransitionSpec? = nil) -> SDUIAction? {
        let previousState = currentState
        startTransition(from: previousState, to: newState, spec: spec)
        let timeInPreviousState = Date().timeIntervalSince(stateEnteredAt) * 1000 // Convert to ms
        
        currentState = newState
        stateEnteredAt = Date()
        claimStartFailed = false
        stateTransitionCount += 1
        
        // `SDUIStateTransitionEvent` is the canonical screen-view signal — it
        // carries `fromState`, `toState`, and `timeInPreviousStateMs`, which
        // lets downstream funnel analysis filter on `variantId` and derive the
        // screen-viewed event without a duplicate.
        trackStateTransition(from: previousState, to: newState, timeInPreviousStateMs: timeInPreviousState)

        return stateActions[newState]?.onEnter
    }
    
    /// Set a value in the values dictionary with analytics tracking
    func setValue(key: String, value: String) {
        values[key] = value

        // Track value set
        trackValueSet(key: key, value: value)
    }

    /// User-initiated offer selection. Emits a single `SDUIValueSetEvent`
    /// on the primary key (carries the campaignId — the one fact analytics
    /// needs to answer "which offer did the user pick"). The derivative
    /// fields are template-rendering conveniences — written to `values` so
    /// `${selectedAdvertiserName}` etc. resolve, but not instrumented; the
    /// campaignId on the primary event is enough to join them downstream.
    func selectOffer(_ offer: Offer, primaryKey: String = "selectedOfferId") {
        writeSelectionValues(for: offer, primaryKey: primaryKey)
        // Move the carousel onto the tapped card. Without this a tap wrote the
        // selection while `currentIndex` stayed on whatever was centred, so the
        // CTA named one advertiser and the claim button targeted another.
        if let index = offers.firstIndex(where: { $0.id == offer.id }) {
            currentIndex = index
        }
        trackValueSet(key: primaryKey, value: offer.id)
    }

    /// Publishes the COMPLETE selection snapshot for `offer`. Direct writes
    /// without analytics — used by `initializeFromConfig` to pre-seed selection
    /// state before `presentationId` is even set, and by `selectOffer` /
    /// `selectCenteredOffer`, so all three paths publish the same key set.
    ///
    /// Every key is written or REMOVED, never left behind: assigning `nil` to a
    /// Swift dictionary subscript deletes the entry. Writing only `if let` (as
    /// this did) left the previous advertiser's logo and description in
    /// `values` when the newly selected offer had none — a stale brand on
    /// screen, which is worse than a placeholder.
    func writeSelectionValues(for offer: Offer, primaryKey: String) {
        values[primaryKey] = offer.id
        values["selectedAdvertiserName"] = offer.organization.name
        values["selectedOfferLogoUrl"] = offer.displayLogoUrl
        values["selectedOfferDescription"] = offer.creativeAdvertiserDescription
        values["selectedOfferPerk"] = offer.perk
        // Variants gate free-trial copy ("free month", "$0 today", "no payment
        // now") on this key. It had no producer in either SDK, so the gate could
        // never match and every offer — including flat discounts — rendered the
        // free-trial branch. A missing `badgeLabel` means the backend did not
        // label this offer a free trial, so it publishes "false": never promise
        // a free month the offer doesn't carry.
        values["selectedOfferIsFreeTrial"] = offer.isFreeTrialOffer ? "true" : "false"
    }

    /// Move `offer` to `index` in the DISPLAY list, so a pick made in an
    /// overflow sheet appears in the visible rows.
    ///
    /// This is the half of the gift flow no template can express.
    /// `offerDisplayOrder` is static config applied once, so picking the sixth
    /// gift left it at position six: the box kept showing gifts one to three
    /// while the CTA named a gift no visible row showed, and no condition can
    /// even detect that state.
    ///
    /// The destination CLAMPS rather than being refused. `setOfferIndex`
    /// refuses an absolute index outside the list because that index has to
    /// name a card it can show. This one names a DESTINATION SLOT, and the
    /// nearest real slot is always a correct answer, so it clamps exactly like
    /// `offerIndexDelta` does.
    ///
    /// It is a MOVE, not a swap: everything between the two positions shifts by
    /// one and keeps its relative order. A swap would scatter the list into an
    /// order the user never chose.
    ///
    /// Impressions stay honest across this. The row probe resolves an offer's
    /// position when it FIRES, and the consumer's ledger is first-write-wins,
    /// so an offer already seen keeps the position it was seen at and a promote
    /// bills nothing again.
    func promoteOffer(_ offer: Offer, to index: Int) {
        guard !offers.isEmpty,
              let from = offers.firstIndex(where: { $0.id == offer.id }) else { return }
        let target = min(max(index, 0), offers.count - 1)
        guard from != target else { return }
        var reordered = offers
        reordered.insert(reordered.remove(at: from), at: target)
        offers = reordered
    }

    /// Drop an offer the user can no longer claim (they already finished it), keeping
    /// the focus on the same card where it survives. Clears a selection that named it.
    func removeOffer(id: String) {
        guard let index = offers.firstIndex(where: { $0.id == id }) else { return }
        offers.remove(at: index)
        if values["selectedOfferId"] == id { values.removeValue(forKey: "selectedOfferId") }
        if let current = currentIndex {
            currentIndex = offers.isEmpty ? nil : min(current > index ? current - 1 : current, offers.count - 1)
        }
    }

    /// Move the focused offer to `index`, the button-driven counterpart of a
    /// swipe.
    ///
    /// It writes BOTH halves of the focus, because writing one is what made the
    /// screen disagree with itself before: `currentIndex` alone moves the
    /// carousel while `currentOffer` still resolves `selectedOfferId`, so the
    /// CTA keeps naming the offer the user has scrolled away from.
    ///
    /// It emits NOTHING. An advance is navigation, not a choice, so it follows
    /// `selectCenteredOffer` rather than `selectOffer`. The tap itself is
    /// already recorded by `trackButtonTap`, and the offer a user commits to is
    /// carried by the claim. A per-advance `SDUIValueSetEvent` would multiply
    /// the selection signal by however many times the user pressed Next.
    ///
    /// An out-of-range index is a no-op.
    func setOfferIndex(_ index: Int, primaryKey: String = "selectedOfferId") {
        guard offers.indices.contains(index) else { return }
        currentIndex = index
        writeSelectionValues(for: offers[index], primaryKey: primaryKey)
    }

    /// Sync the SELECTED offer to the card the carousel has settled on, so the
    /// centered card is always the selected offer. Called when `currentIndex`
    /// changes via the `.scrollPosition(id:)` binding — the user swiped rather
    /// than tapped. Uses the direct, NON-analytics write (`writeSelectionValues`)
    /// because a scroll must not emit a per-card `SDUIValueSetEvent`; the only
    /// scroll signal is `trackScroll`. Indexes into `offers`, the reordered
    /// display list (same order the carousel renders and `currentOffer` reads),
    /// and is a no-op for an out-of-range index or empty list.
    func selectCenteredOffer(at index: Int, primaryKey: String = "selectedOfferId") {
        guard offers.indices.contains(index) else { return }
        writeSelectionValues(for: offers[index], primaryKey: primaryKey)
    }

    /// The logo URL of the currently-selected offer (by `selectedOfferId`),
    /// used to resolve `selectedOfferDominantColor` bindings at render time.
    /// Falls back to the carousel's current offer when nothing is selected.
    var selectedOfferLogoUrl: String? {
        if let selectedOffer { return selectedOffer.displayLogoUrl }
        return values["selectedOfferLogoUrl"] ?? currentOffer?.displayLogoUrl
    }
    
    /// Get a value from the values dictionary
    func getValue(key: String) -> String? {
        return values[key]
    }
    
    /// Check if the current state matches the given state
    func isState(_ state: String) -> Bool {
        return currentState == state
    }
    
    /// Check if a value equals a specific value
    func valueEquals(key: String, value: String) -> Bool {
        return values[key] == value
    }
    
    /// Check if a value exists for the given key
    func hasValue(key: String) -> Bool {
        return values[key] != nil
    }
    
    /// Increment the offers claimed counter
    func incrementOffersClaimed() {
        offersClaimed += 1
    }
    
    // MARK: - Analytics Tracking Methods
    
    /// Track a state transition event
    private func trackStateTransition(from: String, to: String, timeInPreviousStateMs: Double) {
        // Offer rows send none: they would read as the sheet's own screens (decision 60c).
        guard surface == nil, let presentationId = presentationId else { return }
        
        let event = SDUIStateTransitionEvent(
            variant: variantContext,
            fromState: from,
            toState: to,
            presentationId: presentationId,
            timeInPreviousStateMs: timeInPreviousStateMs
        )
        analyticsClient?.track(event)
    }
    
    /// Track a value set event
    private func trackValueSet(key: String, value: String) {
        // Offer rows send none: they would read as sheet selections (decision 60c).
        guard surface == nil, let presentationId = presentationId else { return }
        
        let event = SDUIValueSetEvent(
            variant: variantContext,
            key: key,
            value: value,
            presentationId: presentationId
        )
        analyticsClient?.track(event)
    }
    
    /// Tracks a tap; `campaignId` and `categoryName` name the list item it sat in, since items share an elementId.
    func trackButtonTap(actionType: SDUIActionType, elementId: String? = nil, campaignId: String? = nil, categoryName: String? = nil) {
        guard let presentationId = presentationId else { return }
        
        let event = SDUIButtonTappedEvent(
            variant: variantContext,
            actionType: actionType.rawValue,
            presentationId: presentationId,
            currentState: currentState,
            elementId: elementId,
            campaignId: campaignId,
            categoryName: categoryName,
            surface: surface
        )
        analyticsClient?.track(event)
    }
    
    // MARK: - Scroll Summary

    private var pendingSettles: [SDUIScrollSettle] = []
    private var settlesTruncated = false
    private var cardFramesByScrollView: [String: SDUIOfferCardFrames] = [:]

    /// Where the offer cards of the carousel served as `scrollViewId` are laid out; kept for the sheet's life.
    @MainActor
    func offerCardFrames(in scrollViewId: String) -> SDUIOfferCardFrames {
        if let frames = cardFramesByScrollView[scrollViewId] { return frames }
        let frames = SDUIOfferCardFrames()
        cardFramesByScrollView[scrollViewId] = frames
        return frames
    }

    /// Keeps one user scroll settle for the next summary. Past the cap the oldest goes, because the newest show where the user left.
    func recordScrollSettle(elementId: String, axis: SDUIScrollAxis, offsetPt: Double, campaignId: String?) {
        guard let presentationId, let tMs = PresentationClock.elapsedMs(for: presentationId) else { return }
        pendingSettles.append(SDUIScrollSettle(
            elementId: elementId, axis: axis.rawValue, offsetPt: offsetPt, campaignId: campaignId, tMs: tMs
        ))
        if pendingSettles.count > SDUIScrollSummaryEvent.maxSettles {
            pendingSettles.removeFirst()
            settlesTruncated = true
        }
    }

    /// Sends the settles kept since the last send, if any. Called on close and on background.
    func flushScrollSummary() {
        guard let presentationId, !pendingSettles.isEmpty else { return }
        analyticsClient?.track(SDUIScrollSummaryEvent(
            variant: variantContext, presentationId: presentationId, settles: pendingSettles, truncated: settlesTruncated
        ))
        pendingSettles = []
        settlesTruncated = false
    }

    /// Track a scroll event
    func trackScroll(axis: SDUIScrollAxis, position: Int) {
        guard let presentationId = presentationId else { return }
        
        let event = SDUIScrollEvent(
            variant: variantContext,
            scrollAxis: axis.rawValue,
            scrollPosition: position,
            presentationId: presentationId
        )
        analyticsClient?.track(event)
    }

    // MARK: - Appearance

    /// The presentation's single resolved appearance; the sheet's environment reads this too.
    lazy var appearance: Appearance = Appearance(from: offerContext.uiValues, overrides: offerContext.appearance)

    /// Resolves `color` against the appearance and `values`, with `extraValues` (row-scoped dominant colours) on top.
    func resolveColor(_ color: SDUIColor?, extraValues: [String: String]? = nil) -> Color? {
        color?.resolved(in: appearance, values: mergedValues(extraValues))
    }

    /// `resolveColor` for a colour drawn as text, where a code accent reads on the background.
    func resolveTextColor(_ color: SDUIColor?, extraValues: [String: String]? = nil) -> Color? {
        color?.resolvedAsText(in: appearance, values: mergedValues(extraValues))
    }

    private func mergedValues(_ extraValues: [String: String]?) -> [String: String] {
        guard let extraValues, !extraValues.isEmpty else { return values }
        return values.merging(extraValues) { _, new in new }
    }
}


// MARK: - Sheet motion between screens

extension SDUIContext {
    /// Starts the motion of a `setState`: a running one ends at its end poses first. Under Reduce Motion, or
    /// with no transition, no exit and nothing kept, the screens change at once as before.
    func startTransition(from: String, to: String, spec: SDUIStateTransitionSpec?) {
        endTransition()
        guard from != to, !reduceMotion(), let root = rootElement else { return }
        let branches = root.changedBranches(from: from, to: to)
        let kept = Set(branches.removed.flatMap(\.persistKeys)).intersection(branches.added.flatMap(\.persistKeys))
        // The leaving branch draws in `from`, still the current state here, so its nested conditionals read that.
        // Below iOS 17 no sheet draws, so only the state decides there.
        var matches: (SDUICondition) -> Bool = { $0.stateResult(from) ?? true }
        if #available(iOS 17.0, *) {
            let evaluator = SDUIElementRenderer(element: .empty, context: self)
            matches = { $0.stateResult(from) ?? evaluator.evaluateCondition($0) }
        }
        let longestExit = branches.removed.map { $0.longestExit(skipping: kept, matches: matches) }.max() ?? 0
        guard spec != nil || longestExit > 0 || !kept.isEmpty else { return }
        let transition = SDUIStateTransition(from: from, to: to, spec: spec, longestExit: longestExit, keptKeys: kept)
        transition.setPaused(motionPaused, at: Date())
        stateTransition = transition
        scheduleTransitionTimer()
    }

    /// Wakes at the next milestone of the running transition, on the sheet's time.
    private func scheduleTransitionTimer() {
        transitionTimer?.cancel()
        guard let transition = stateTransition, !motionPaused else { return }
        let left = transition.nextMilestone - transition.elapsed(at: Date())
        transitionTimer = Task { @MainActor [weak self] in
            if left > 0 { try? await Task.sleep(nanoseconds: sduiSleepNanoseconds(left)) }
            guard !Task.isCancelled, let self, self.stateTransition === transition else { return }
            if !transition.leavingGone, transition.holdEnd < transition.end {
                transition.markLeavingGone()
                self.objectWillChange.send()
                self.scheduleTransitionTimer()
            } else {
                self.stateTransition = nil
            }
        }
    }

    /// Ends a running screen change at its end poses.
    private func endTransition() {
        guard let running = stateTransition else { return }
        running.finish()
        transitionTimer?.cancel()
        stateTransition = nil
    }

    private func flowPausedChanged() {
        stateTransition?.setPaused(motionPaused, at: Date())
        scheduleTransitionTimer()
    }

    /// Fires a completion's action: `setState`, `setValue` and `close` only.
    func performTimedAction(_ action: SDUIAction) { performTimedAction(action, chain: 0, mayClaim: false) }

    /// Fires an element's own `after`: a completion's actions, plus a claim into the external browser.
    func performAfterAction(_ action: SDUIAction) { performTimedAction(action, chain: 0, mayClaim: true) }

    /// A state a completion enters runs its `onEnter` under the same rule, so no chain reaches an action that needs a
    /// tap; `chain` stops a loop of states.
    private func performTimedAction(_ action: SDUIAction, chain: Int, mayClaim: Bool) {
        guard allowsAction(action.type) else {
            Logger.debug("[SDUI] \(action.type) from a completion ignored: a Yes is waiting for the server")
            return
        }
        switch action.type {
        case .setState:
            guard let state = action.setState, let onEnter = setState(state, transition: action.transition), chain < 8 else { return }
            performTimedAction(onEnter, chain: chain + 1, mayClaim: false)
        case .setValue:
            if let key = action.setValueKey, let value = action.setValueValue { setValue(key: key, value: value) }
        case .close:
            (onFlowAction ?? onAction)(action, nil)
        case .claimOffer where mayClaim:
            // The claim in flight owns the screen and its routes.
            guard !isClaimInFlight() else {
                Logger.debug("[SDUI] A timer's claim ignored: a claim is in flight")
                return
            }
            guard allowsTimedClaim, isClaimEnabled else {
                Logger.warn(.presentation, allowsTimedClaim
                    ? "[SDUI] A timer's claim ignored: the host has claims switched off"
                    : "[SDUI] A timer claims only into the external browser; claimOffer ignored")
                // A refused claim goes where its variant says a failure goes; with nowhere, the hold lifts.
                if let failure = action.onFailureState {
                    performTimedAction(.setState(failure), chain: chain + 1, mayClaim: false)
                } else if !allowsTimedClaim {
                    claimDidNotStart()
                }
                return
            }
            incrementOffersClaimed()
            (onFlowAction ?? onAction)(action, currentOffer)
        default:
            Logger.warn(.presentation, "[SDUI] A completion may only setState, setValue or close; \(action.type) ignored")
        }
    }
}
