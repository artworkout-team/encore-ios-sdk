// One embed's offer session: the user's sheet variant and arm, a search marked `surface: embedded`, the
// variant's offer block, and the sheet's own view model in its embedded mode for impressions and claims.

import Combine
import SwiftUI

@available(iOS 17.0, *)
@MainActor
final class OfferRowsModel: ObservableObject {
    enum Phase {
        case loading
        /// Nothing to draw: no offers, no embeddable block, not configured. The view takes zero height.
        case empty
        case ready(Session)
    }

    /// What a loaded embed draws with.
    struct Session {
        let config: SDUIConfig
        let context: SDUIContext
        let viewModel: OfferSheetViewModel
        let response: OfferResponse
        let presentationId: String
        let userId: String
        let offerContext: OfferContext
        let layout: PresentationLayout
        let isGrid: Bool
        /// The whole sheet, skinned, for a D-8 `setState` or the see-all sheet.
        let sheetLayout: PresentationLayout?
        /// The dropdown header's skin (`component: "offerRowsHeader"`), and whether the rows draw transparent.
        let headerStyle: SkinComponentStyle?
        let transparent: Bool
        /// The offers the block's loop draws: its `offset` and `limit` applied, so the labels match the rows.
        let shownCount: Int
        /// What the block was drawn from and with, so a new scheme, row container, host background or grid
        /// style redraws it without a search.
        let source: Source
        let inputs: DrawInputs

        /// This session drawn again: the same presentation, offers and impressions.
        func redrawn(_ drawn: Drawn, inputs: DrawInputs) -> Session {
            Session(config: drawn.config, context: context, viewModel: viewModel, response: response, presentationId: presentationId,
                    userId: userId, offerContext: offerContext, layout: drawn.layout, isGrid: drawn.isGrid, sheetLayout: sheetLayout,
                    headerStyle: headerStyle, transparent: drawn.transparent, shownCount: shownCount, source: source, inputs: inputs)
        }
    }

    /// The variant's block and copy, before the mount's options draw it.
    struct Source {
        let block: OfferRowsBlock
        let rows: PresentationLayout
        let offerContext: OfferContext
    }

    /// The mount's inputs the drawn block depends on.
    struct DrawInputs: Equatable {
        var rowContainer: EncoreOfferRows.RowContainer
        var hostBackground: UIColor?
        var scheme: ColorScheme
        var gridStyle: EncoreOfferRows.GridStyle
    }

    /// The block as one set of inputs draws it.
    struct Drawn {
        let config: SDUIConfig
        let layout: PresentationLayout
        let isGrid: Bool
        let transparent: Bool
        let surface: OfferRenderSurface
    }

    /// The display mode after the section 5 rules: a headerless dropdown nobody can open draws inline.
    enum Display: Equatable {
        case inline
        case dropdown(header: Bool)
    }

    /// The sheet a D-8 `setState` opens, on the same presentation.
    struct SheetRequest: Identifiable {
        let id = UUID()
        let state: String?
        let selectedOfferId: String?
    }

    let objectWillChange = ObservableObjectPublisher()
    @DirectPublished private(set) var phase: Phase = .loading
    @DirectPublished var sheetRequest: SheetRequest?
    /// The rows are drawn open. Always true inline.
    @DirectPublished private(set) var expanded: Bool

    let display: Display
    let clip = OfferRowsClip()
    /// The current session's presentation has started: its first expand, or a mount drawn open.
    private(set) var presented = false
    /// An expand waiting on a search; its toggle is sent when the search lands.
    @DirectPublished private(set) var pendingExpand: OfferRowsToggledEvent.Source?
    /// When the loaded set counts as stale, as a trigger's held set does (`TriggerSheet.regateTime`).
    private(set) var staleAt: Date?
    /// The presentation of the set that landed last; nil while none has, or it was empty.
    private(set) var loadedPresentationId: String?
    private var searching = false
    /// Each expand's number, so only the latest one's settle lifts the probe pause.
    private var expandGeneration = 0
    /// The clock the stale check reads; tests replace it.
    var now: () -> Date = Date.init
    /// Sends a toggle event; tests replace it.
    var track: (OfferRowsToggledEvent) -> Void = { analyticsClient?.track($0) }
    /// Starts a search with this `purpose`; tests replace it.
    lazy var search: (String) -> Void = { [weak self] purpose in self?.load(purpose: purpose) }
    /// Runs `change` with the system spring (a snap under Reduce Motion), then `settled` once it has finished.
    var animate: (_ change: @escaping () -> Void, _ settled: @escaping () -> Void) -> Void = OfferRowsModel.springAnimate

    let placement: String
    /// The label the search and the events send: trimmed and cut at 64, as `Encore.placement(_:)` sends it.
    let placementLabel: String?
    var options: EncoreOfferRowsOptions
    var onResult: ((EncoreOfferRows.Outcome) -> Void)?
    /// The scheme the rows draw in, for the contrast guard.
    var resolveScheme: ColorScheme = .light
    private var loadTask: Task<Void, Never>?
    private var started = false
    /// The presentation whose sheet the rows opened, so a reopen sends no second triggered and success.
    private var sheetOpenedFor: String?
    /// The last load found Encore not configured; `configure()` starts it again.
    private(set) var awaitingConfigure = false
    /// Whether Encore is configured; tests replace it.
    var isConfigured: () -> Bool = { entitlementsManager != nil && offersManager != nil && sduiConfigManager != nil }
    private var cancellables: Set<AnyCancellable> = []

    init(placement: String, options: EncoreOfferRowsOptions) {
        self.placement = placement
        placementLabel = PlacementLabel.sanitized(placement)
        self.options = options
        display = Self.resolve(options.display, bound: options.expanded != nil)
        if display == .inline {
            expanded = true
        } else {
            expanded = options.expanded?.wrappedValue ?? options.initiallyExpanded
        }
        clip.paused = !expanded
        let center = NotificationCenter.default
        center.publisher(for: .encoreIdentityDidChange)
            .sink { [weak self] _ in MainDelivery.run { self?.identityChanged() } }
            .store(in: &cancellables)
        center.publisher(for: .encoreDidConfigure)
            .sink { [weak self] _ in MainDelivery.run { self?.configured() } }
            .store(in: &cancellables)
    }

    /// The section 5 rules, warning once per mount when the host's options contradict the mode.
    static func resolve(_ display: EncoreOfferRows.Display, bound: Bool) -> Display {
        switch display {
        case .inline:
            if bound { Logger.warn(.presentation, "[ROWS] expanded is ignored with display .inline; the rows are always shown") }
            return .inline
        case .dropdown(header: .default):
            return .dropdown(header: true)
        case .dropdown(header: .none):
            guard bound else {
                Logger.warn(.presentation, "[ROWS] .dropdown(header: .none) needs an expanded binding; drawing the rows inline")
                return .inline
            }
            return .dropdown(header: false)
        }
    }

    /// Loads once per mount, and again on a new user or once Encore is configured: a prefetch when the rows
    /// start closed, else the presentation's own search.
    func loadIfNeeded() {
        guard !started else { return }
        started = true
        begin()
    }

    private func begin() {
        guard isConfigured() else {
            Logger.warn(.presentation, "[ROWS] Encore is not configured; the rows load once it is")
            awaitingConfigure = true
            return finish(.empty)
        }
        awaitingConfigure = false
        searching = true
        // An open waiting on the set counts as open, so its search is a show.
        search(target ? OfferSearchPurpose.show : OfferSearchPurpose.prefetch)
    }

    /// A new user or language: the last user's offers and sheet go, and the rows load again, as triggers do.
    func identityChanged() {
        guard started else { return }
        loadTask?.cancel()
        sheetRequest = nil
        phase = .loading
        loadedPresentationId = nil
        staleAt = nil
        presented = false
        begin()
    }

    private func configured() {
        guard started, awaitingConfigure else { return }
        begin()
    }

    /// The inputs the next draw uses.
    var inputs: DrawInputs {
        DrawInputs(rowContainer: options.rowContainer, hostBackground: options.hostBackground, scheme: resolveScheme,
                   gridStyle: options.gridStyle)
    }

    /// Draws the loaded block again for the current inputs, keeping the search, session and impressions.
    func redraw() {
        guard case .ready(let session) = phase, session.inputs != inputs,
              let drawn = Self.draw(session.source, inputs: inputs) else { return }
        session.viewModel.surface = drawn.surface
        phase = .ready(session.redrawn(drawn, inputs: inputs))
    }

    private func load(purpose: String) {
        searching = true
        loadTask?.cancel()
        loadTask = Task { [weak self] in await self?.load(purpose: purpose) }
    }

    // MARK: - Expand and collapse

    /// The open state the host and the header see: open, or an expand waiting on its search.
    var target: Bool { expanded || pendingExpand != nil }

    /// Opens or closes the rows (design section 5). An expand on a stale or missing set searches first.
    func setExpanded(_ open: Bool, source: OfferRowsToggledEvent.Source) {
        guard display != .inline, open != target else { return }
        guard open else {
            if pendingExpand != nil { return pendingExpand = nil }
            expandGeneration += 1
            clip.paused = true
            animate({ [weak self] in self?.expanded = false }, {})
            return sendToggle(false, source: source)
        }
        pendingExpand = source
        if searching { return }
        if loadedPresentationId != nil, !isStale {
            pendingExpand = nil
            return present(source: source)
        }
        // A stale set, or none: a new search and a new presentation.
        searching = true
        search(OfferSearchPurpose.show)
    }

    /// "See all (N)" grew the rows in place.
    func seeAllExpanded() {
        sendToggle(true, source: .seeAll)
    }

    private var isStale: Bool { staleAt.map { !(now() < $0) } ?? false }

    private func present(source: OfferRowsToggledEvent.Source) {
        // A prefetched set's render time starts here, not when it landed while closed.
        if !presented, let id = loadedPresentationId { ServeTimings.responseArrived(for: id) }
        presented = true
        expandGeneration += 1
        let generation = expandGeneration
        animate({ [weak self] in self?.expanded = true }, { [weak self] in
            // Impressions wait for this expand to settle; a later close or expand owns the pause.
            guard let self, self.expanded, self.expandGeneration == generation else { return }
            self.clip.paused = false
        })
        sendToggle(true, source: source)
    }

    private func sendToggle(_ open: Bool, source: OfferRowsToggledEvent.Source) {
        let presentationId = presented ? loadedPresentationId : nil
        track(OfferRowsToggledEvent(expanded: open, source: source, presentationId: presentationId, placementId: placementLabel))
    }

    /// A loaded set replaces the last one: a new presentation, open now if an expand waited on it.
    private func landed(_ next: Phase) {
        phase = next
        var presentationId: String?
        if case .ready(let session) = next { presentationId = session.presentationId }
        landed(presentationId: presentationId)
    }

    /// The state machine's half of a landing, apart from the session it draws.
    func landed(presentationId: String?) {
        searching = false
        loadedPresentationId = presentationId
        staleAt = presentationId == nil ? nil : Self.staleAt(loadedAt: now())
        presented = display == .inline || (expanded && pendingExpand == nil)
        guard let source = pendingExpand else { return }
        pendingExpand = nil
        guard presentationId != nil else {
            expanded = false
            clip.paused = true
            return sendToggle(true, source: source)
        }
        present(source: source)
    }

    /// A failed search: the open it waited on did not happen and sends nothing. A set that had landed stays with
    /// its header, so the user can try again; with none, the rows draw nothing.
    func searchFailed() {
        pendingExpand = nil
        guard loadedPresentationId != nil else { return landed(.empty) }
        searching = false
    }

    /// The age a trigger's held set goes stale at, before the offers cache drops it (`TriggerSheet.regateTime`).
    static func staleAt(loadedAt: Date) -> Date {
        TriggerSheet.regateTime(forExpiry: loadedAt.addingTimeInterval(OffersCache.liveTTL), now: loadedAt)
    }

    private static func springAnimate(_ change: @escaping () -> Void, _ settled: @escaping () -> Void) {
        guard !UIAccessibility.isReduceMotionEnabled else {
            change()
            return settled()
        }
        withAnimation(.spring, change, completion: settled)
    }

    private func load(purpose: String) async {
        guard let entitlementsManager, let offersManager, let sduiConfigManager else {
            Logger.warn(.presentation, "[ROWS] Encore is not configured; the rows load once it is")
            awaitingConfigure = true
            return finish(.empty)
        }
        let useCase = UseCase.rewardUsers
        let userId = entitlementsManager.currentUserId
        await remoteConfigManager?.loadConfig(for: useCase, userId: userId, sdkVersion: Encore.sdkVersion, language: userManager?.language)
        guard !Task.isCancelled else { return }
        let config = remoteConfigManager?.config(for: useCase)
        let strings = SDKStrings.current
        let presentationId = UUID().uuidString
        var snapshot = OfferSheetCoordinator.snapshotLayout(for: useCase, presentationId: presentationId, strings: strings, from: sduiConfigManager)
        #if DEBUG
        if let dev = SDUIDevConfig.devRowsTemplate {
            snapshot = snapshot ?? PresentationLayout(config: nil, variantId: nil, experimentId: nil, renderedVariantId: nil)
            snapshot?.rawTemplate = dev
            snapshot?.config = try? JSONDecoder().decode(SDUIConfig.self, from: dev)
        }
        #endif
        guard let snapshot, snapshot.config != nil else {
            Logger.info(.presentation, "[ROWS] No reward template resolved; the rows draw nothing")
            return finish(.empty)
        }
        guard let resolved = Self.embeddedBlock(snapshot, presentationId: presentationId) else { return finish(.empty) }

        // From the drawn variant's sheet, so a D-10 fallback draws and opens the default's copy and flow.
        let offerContext = OfferContext(
            uiValues: resolved.sheet.uiValues ?? config?.ui.values, entitlements: config?.entitlements, useCase: useCase,
            appearance: options.appearance, publisherReward: options.publisherReward,
            servedLocale: remoteConfigManager?.servedLocale(for: useCase), strings: strings)

        let sheetLayout = SheetSkinPresentation.skinned(resolved.sheet, for: offerContext)
        let source = Source(block: resolved.block, rows: resolved.rows, offerContext: offerContext)
        let inputs = self.inputs
        guard let drawn = Self.draw(source, inputs: inputs) else { return finish(.empty) }

        do {
            let fetched = try await offersManager.fetchOffers(
                userId: userId,
                attributes: userManager?.requestAttributes ?? entitlementsManager.userAttributes,
                variantId: drawn.layout.variantId,
                placementId: placementLabel,
                useCase: useCase,
                cachePlacementId: remoteConfigManager?.cachePlacement(for: placement),
                purpose: purpose,
                context: .offerRows,
                reusesCache: false
            )
            let response = Encore.shared.completedCampaigns.excluding(from: fetched, userId: userId)
            guard !Task.isCancelled else { return }
            Self.searchLanded(requestId: response.requestId, presentationId: presentationId,
                              startsRender: purpose == OfferSearchPurpose.show)
            guard !response.offerList.isEmpty else { return finish(.empty) }

            ready(makeSession(source, drawn: drawn, inputs: inputs, response: response, userId: userId,
                              presentationId: presentationId, sheetLayout: sheetLayout))
        } catch {
            guard !Task.isCancelled else { return }
            Logger.warn(.presentation, "[ROWS] Offer search failed: \(error)")
            onResult?(.failed(error as? EncoreError ?? .domain("\(error)")))
            searchFailed()
        }
    }

    /// The search behind `presentationId` landed: its request id for the events, and the start of `offersRenderMs`
    /// unless it is a prefetch, whose render time starts at the first open.
    static func searchLanded(requestId: String?, presentationId: String, startsRender: Bool = true) {
        PresentationRequestIds.register(requestId, for: presentationId)
        if startsRender { ServeTimings.responseArrived(for: presentationId) }
    }

    /// A loaded session draws, redrawn if its draw inputs changed while it searched.
    func ready(_ session: Session) {
        landed(.ready(session))
        redraw()
    }

    private func finish(_ phase: Phase) {
        // A search replaced by a newer one (or a new user's) lands nothing.
        guard !Task.isCancelled else { return }
        landed(phase)
    }

    /// The skinned block for `inputs`: the row container after its contrast guard, then the grid style.
    static func draw(_ source: Source, inputs: DrawInputs) -> Drawn? {
        let context = source.offerContext
        let strings = context.strings
        let container = OfferRowsContainer.resolve(inputs.rowContainer, hostBackground: inputs.hostBackground, scheme: inputs.scheme)
        let carousel = source.block.isGrid && inputs.gridStyle == .carousel
        var transparent = false
        let skinned = SheetSkinPresentation.skinned(
            source.rows, app: context.appearance?.sheet, served: context.uiValues?.skin,
            scheme: SheetSkinPresentation.scheme(for: context.appearanceMode),
            iconLabel: { icon, action in
                SDUIIconButtonLabel.label(action: action.flatMap(SDUIActionType.init(rawValue:)), glyph: icon, strings: strings)
            },
            afterSkin: { template in
                // After the skin, so the mount's container wins over the portal for these properties (D-11).
                if container == .transparent {
                    transparent = OfferRowsBlockBuilder.makeTransparent(template)
                    if !transparent { Logger.warn(.presentation, "[ROWS] The block's offer text has fixed colours; drawing filled rows") }
                }
                return carousel ? OfferRowsBlockBuilder.makeCarousel(template) : template
            })
        guard let skinned, let config = skinned.config else { return nil }
        let surface = OfferRenderSurface.embedded(
            rowContainer: transparent ? "transparent" : "filled",
            blockLayout: source.block.isGrid ? (carousel ? "carousel" : "grid") : nil)
        return Drawn(config: config, layout: skinned, isGrid: source.block.isGrid && !carousel, transparent: transparent, surface: surface)
    }

    /// The embeddable block, with `sheet` the whole sheet of the variant drawn and `rows` the block alone. When the
    /// arm's block cannot stand alone, both are the served default's (D-10).
    static func embeddedBlock(_ layout: PresentationLayout, presentationId: String)
        -> (block: OfferRowsBlock, sheet: PresentationLayout, rows: PresentationLayout)? {
        var sheet = layout
        let intended = layout.variantId
        let refusal: OfferRowsBlockBuilder.Refusal
        switch layout.rawTemplate.flatMap({ try? SkinJSON.parse($0) }).map(OfferRowsBlockBuilder.build) {
        case .success(let block)?:
            // A default the server already sent in place of a 3D arm (`stage: server`), as the sheet stamps it.
            if let record = layout.sceneFallback { PresentationSceneFallbacks.register(record, for: presentationId) }
            return cut(block, from: sheet)
        case .failure(let reason)?:
            refusal = reason
        case nil:
            refusal = .noTag
        }
        // The backend tags only blocks that can stand alone, so a tagged block that cannot is its bug, not a list here.
        if refusal != .noTag {
            Logger.warn(.presentation, "[ROWS] Variant \(intended ?? "nil") is tagged embeddable but its block cannot stand alone (\(refusal.rawValue)); a backend bug. Drawing the default's block")
        }
        guard let raw = layout.sceneFallbackVariant?.rawTemplate,
              case .success(let block)? = (try? SkinJSON.parse(raw)).map(OfferRowsBlockBuilder.build) else {
            Logger.warn(.presentation, "[ROWS] Variant \(intended ?? "nil") is not embeddable (\(refusal.rawValue)) and no default was served; the rows draw nothing")
            return nil
        }
        sheet.renderSceneFallback(reason: PresentationSceneFallbacks.notEmbeddable)
        guard sheet.config != nil, let resolved = cut(block, from: sheet) else { return nil }
        if refusal == .noTag { Logger.info(.presentation, "[ROWS] Variant \(intended ?? "nil") is not tagged embeddable; drawing the default's block") }
        if intended != nil, let record = sheet.sceneFallback { PresentationSceneFallbacks.register(record, for: presentationId) }
        return resolved
    }

    /// `sheet` with the block as its template. Decoded here, so a skin pass that fails later falls back to the
    /// block, never the whole sheet.
    private static func cut(_ block: OfferRowsBlock, from sheet: PresentationLayout)
        -> (block: OfferRowsBlock, sheet: PresentationLayout, rows: PresentationLayout)? {
        guard let decoded = decode(block) else { return nil }
        var rows = sheet
        rows.config = decoded
        rows.rawTemplate = block.template.serialized()
        return (block, sheet, rows)
    }

    private static func decode(_ block: OfferRowsBlock) -> SDUIConfig? {
        do {
            return try JSONDecoder().decode(SDUIConfig.self, from: block.template.serialized())
        } catch {
            Logger.warn(.presentation, "[ROWS] The offer block did not decode: \(error)")
            return nil
        }
    }

    /// The session for one landed search: its view model, context, events and row taps.
    func makeSession(_ source: Source, drawn: Drawn, inputs: DrawInputs, response: OfferResponse, userId: String,
                     presentationId: String, sheetLayout: PresentationLayout?) -> Session {
        let config = drawn.config
        let layout = drawn.layout
        let offerContext = source.offerContext
        let headerStyle = SheetSkinReader.resolveSheetSkin(
            offerContext.appearance?.sheet, portal: offerContext.uiValues?.skin.map(SkinJSON.init), warn: { _ in }
        ).components[OfferRowsHeader.component]
        let context = SDUIContext(offers: response.offerList, currentIndex: 0, offerContext: offerContext, onAction: { _, _ in })
        let viewModel = OfferSheetViewModel(
            offerResponse: response, userId: userId, presentationId: presentationId, placementId: placement,
            placementLabel: placementLabel, offerContext: offerContext, completionHandler: resultHandler(),
            layout: config, layoutDecided: true, claimVariantId: layout.renderedVariantId, skinId: layout.skinId,
            surface: drawn.surface)
        context.isClaimEnabled = Encore.shared.isClaimEnabled
        context.surface = drawn.surface.eventValue
        viewModel.bindEmbedded(sduiContext: context)
        viewModel.routeActions(from: context)
        viewModel.setVariantMetadata(variantId: layout.variantId, experimentId: layout.experimentId, context: context)
        // The block draws in its initial state; an onEnter action belongs to the sheet's screen, not the rows.
        _ = context.initializeFromConfig(config)
        context.onOfferVisible = { [weak viewModel] offer, displayIndex, _ in
            viewModel?.trackSDUIOfferImpression(offer, displayIndex: displayIndex)
        }
        if let action = Self.primaryAction(source.block.tap) {
            context.onOfferSelected = { [weak self, weak viewModel] offer in
                self?.runPrimaryAction(action, for: offer, viewModel: viewModel)
            }
        }
        return Session(config: config, context: context, viewModel: viewModel, response: response,
                       presentationId: presentationId, userId: userId, offerContext: offerContext, layout: layout,
                       isGrid: drawn.isGrid, sheetLayout: sheetLayout, headerStyle: headerStyle, transparent: drawn.transparent,
                       shownCount: source.block.shownCount(of: response.offerList.count), source: source, inputs: inputs)
    }

    private static func primaryAction(_ tap: OfferRowsTap) -> SDUIAction? {
        guard case .primaryButton(let data) = tap else { return nil }
        do {
            return try JSONDecoder().decode(SDUIAction.self, from: data)
        } catch {
            Logger.warn(.presentation, "[ROWS] The primary button's action did not decode, so a row tap only selects: \(error)")
            return nil
        }
    }

    /// D-8: a selecting row runs the variant's `primaryButton` for the offer it selected.
    private func runPrimaryAction(_ action: SDUIAction, for offer: Offer, viewModel: OfferSheetViewModel?) {
        Logger.info(.presentation, "[ROWS] Row \(offer.id) selected; running the primary button's \(action.type.rawValue)")
        switch action.type {
        case .claimOffer:
            var inline = action
            // The thank-you screen is the sheet's; inline, the claim ends at the browser's return.
            inline.onSuccessState = nil
            viewModel?.handleSDUIAction(inline, offer: offer)
        case .setState:
            guard let state = action.setState else { return }
            openSheet(state: state, selectedOfferId: offer.id)
        default:
            viewModel?.handleSDUIAction(action, offer: offer)
        }
    }

    /// The offer sheet over the host, on this embed's presentation: the variant's flow at `state`, or its start.
    func openSheet(state: String?, selectedOfferId: String?) {
        guard case .ready(let session) = phase else { return }
        // The first open is triggered and a success, or a failure, on the rows' presentation (60d, H1); a reopen sends neither.
        let first = sheetOpenedFor != session.presentationId
        sheetOpenedFor = session.presentationId
        guard let sheet = session.sheetLayout, sheet.config != nil else {
            Logger.warn(.presentation, "[ROWS] The tapped row opens a sheet, but the variant's sheet did not decode; nothing opens")
            guard first else { return }
            trackTriggered(session, variantId: session.layout.variantId, experimentId: session.layout.experimentId)
            analyticsClient?.track(OfferPresentationFailedEvent(
                reason: .error(.domain("the rows' sheet did not decode")), presentationId: session.presentationId,
                variantId: session.layout.variantId, experimentId: session.layout.experimentId, useCase: .rewardUsers,
                placementId: placementLabel))
            return
        }
        sheetRequest = SheetRequest(state: state, selectedOfferId: selectedOfferId)
        onResult?(.openedSheet)
        guard first else { return }
        PresentationClock.markShown(session.presentationId)
        trackTriggered(session, variantId: sheet.variantId, experimentId: sheet.experimentId)
        analyticsClient?.track(OfferPresentationSuccessEvent(
            presentationId: session.presentationId, offerCount: "\(session.response.offerCount)", variantId: sheet.variantId,
            experimentId: sheet.experimentId, useCase: .rewardUsers, placementId: placementLabel,
            display: DisplayContext.current(appearance: session.offerContext.appearanceMode.userInterfaceStyle)))
    }

    private func trackTriggered(_ session: Session, variantId: String?, experimentId: String?) {
        analyticsClient?.track(OfferPresentationTriggeredEvent(
            presentationId: session.presentationId, variantId: variantId, experimentId: experimentId,
            useCase: .rewardUsers, placementId: placementLabel))
    }

    /// A handler that reports each claim and re-arms itself, because one embed can claim many times.
    private func resultHandler() -> SheetDismissHandler {
        SheetDismissHandler { [weak self] result in
            guard let self else { return }
            if case .ready(let session) = self.phase { session.viewModel.completionHandler = self.resultHandler() }
            switch result {
            case .success(let presentation):
                if let claim = presentation.advertiser?.claimedOffer { self.onResult?(.claimed(claim)) }
            case .failure(let error):
                self.onResult?(.failed(error))
            }
        }
    }
}

/// The resolved row container for one embed.
enum OfferRowsContainer {
    case transparent, filled

    /// `.automatic` is the skin's order, which draws filled today (D-11). A transparent row whose primary
    /// text would read under 4.5:1 on the host's background draws filled.
    static func resolve(_ option: EncoreOfferRows.RowContainer, hostBackground: UIColor?, scheme: ColorScheme) -> OfferRowsContainer {
        guard option == .transparent else { return .filled }
        guard let hostBackground, let background = rgba(hostBackground, scheme: scheme),
              let text = rgba(.label, scheme: scheme) else { return .transparent }
        guard AppearanceHex.RGBA.contrastRatio(text, background) >= 4.5 else {
            Logger.warn(.presentation, "[ROWS] Offer text reads under 4.5:1 on hostBackground; drawing filled rows")
            return .filled
        }
        return .transparent
    }

    private static func rgba(_ color: UIColor, scheme: ColorScheme) -> AppearanceHex.RGBA? {
        let resolved = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard resolved.getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        func byte(_ v: CGFloat) -> UInt8 { UInt8((min(max(v, 0), 1) * 255).rounded()) }
        return AppearanceHex.RGBA(r: byte(r), g: byte(g), b: byte(b), a: 255)
    }
}
