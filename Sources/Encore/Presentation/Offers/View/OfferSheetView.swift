//
//  OfferSheetView.swift
//  Encore
//
//  Unified offer sheet view that uses server-driven UI by default,
//  with hardcoded fallback layout when SDUI config is unavailable.
//

import SwiftUI

// MARK: - Main Sheet View

@available(iOS 17.0, *)
struct OfferSheetView: View {
    @StateObject private var viewModel: OfferSheetViewModel
    @StateObject private var sduiContext: SDUIContext
    /// Closes a sheet SwiftUI presented; the fork's own hosts close through `presentationHost`.
    @Environment(\.dismiss) private var environmentDismiss

    /// The layout this presentation renders, taken once when it mounts: a config
    /// that lands mid-sheet (a language change) must not swap the template
    /// under the context's copy, and the recursive config tree stays out of
    /// repeated config lookups during body evaluation.
    @State private var config: SDUIConfig?
    /// The variant and experiment analytics report, taken with `config`.
    @State private var variantId: String?
    @State private var experimentId: String?
    /// The app is in the background: loops and animated images hold their frame.
    @State private var inBackground = false

    /// Computed property to determine the preferred color scheme based on appearance mode
    private var preferredColorScheme: ColorScheme? {
        switch viewModel.offerContext.appearanceMode {
        case .light:
            return .light
        case .dark:
            return .dark
        case .auto:
            return nil // Follow system settings
        }
    }

    private let initialStateOverride: String?
    /// Who closes this sheet. Nil when SwiftUI presented it (embedded rows), whose `dismiss` closes it.
    private let presentationHost: OfferSheetPresentationHost?
    private let onDismiss: (() -> Void)?
    private let hasOverlayWindow: Bool
    /// Embedded rows opening the sheet (D-8): the offer the user tapped there.
    private let initialSelectionId: String?

    init(
        offerResponse: OfferResponse,
        userId: String,
        presentationId: String,
        placementId: String,
        placementLabel: String?,
        offerContext: OfferContext,
        initialStateOverride: String? = nil,
        initiallyPurchased: Bool = false,
        layout: PresentationLayout? = nil,
        presentationHost: OfferSheetPresentationHost? = nil,
        onDismiss: (() -> Void)? = nil,
        hasOverlayWindow: Bool = true,
        initialSelectionId: String? = nil,
        onCompletion: @escaping (Result<PresentationResult, EncoreError>) -> Void
    ) {
        self.initialSelectionId = initialSelectionId
        self.initialStateOverride = initialStateOverride
        self.presentationHost = presentationHost
        self.onDismiss = onDismiss
        self.hasOverlayWindow = hasOverlayWindow
        let decided = layout != nil
        let layout = layout ?? sduiConfigManager?.presentationLayout(for: offerContext.useCase, strings: offerContext.strings)
        _config = State(initialValue: layout?.config)
        _variantId = State(initialValue: layout?.variantId)
        _experimentId = State(initialValue: layout?.experimentId)

        let handler = SheetDismissHandler(onCompletion: onCompletion, initiallyPurchased: initiallyPurchased)
        _viewModel = StateObject(wrappedValue: OfferSheetViewModel(
            offerResponse: offerResponse,
            userId: userId,
            presentationId: presentationId,
            placementId: placementId,
            placementLabel: placementLabel,
            offerContext: offerContext,
            completionHandler: handler,
            layout: layout?.config,
            layoutDecided: decided,
            claimVariantId: layout?.renderedVariantId,
            skinId: layout?.skinId
        ))

        // Create SDUI context with offer context (includes remote config + IAP data)
        _sduiContext = StateObject(wrappedValue: SDUIContext(
            offers: offerResponse.offerList,
            currentIndex: 0,
            offerContext: offerContext,
            onAction: { _, _ in } // Wired properly in setupContext
        ))
    }

    var body: some View {
        Group {
            if let loadedConfig = config {
                sduiContent(loadedConfig)
            } else {
                fallbackContent
            }
        }
        .overlay(alignment: .topLeading) {
            // A full-screen sheet showing a scene, or a held screen whose claim can't run, always has a way out.
            if SceneCoverExit.isShown(isFullScreen: config?.presentationStyle == .fullScreenCover, mountedScenes: sduiContext.mountedScenes,
                                     servedCloses: sduiContext.servedCloses, heldWithoutClaim: sduiContext.isHeldWithoutClaim) {
                SceneCoverExit(strings: viewModel.offerContext.strings) {
                    viewModel.completionHandler.stageDismissal(.userTappedClose)
                    closeSheet()
                }
            }
        }
        .overlay {
            if viewModel.verificationState != .idle {
                VerificationPendingView(
                    strings: viewModel.offerContext.strings,
                    isTimedOut: viewModel.verificationState == .timedOut,
                    onRetry: { viewModel.retryVerification() },
                    onCancel: { viewModel.cancelVerification() }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.ultraThinMaterial)
                .transition(.opacity)
            }
        }
        .modifier(columnModifier)
        .animation(.easeInOut(duration: 0.3), value: viewModel.verificationState != .idle)
        .onAppear {
            setupContext()

            // Set variant metadata for analytics
            viewModel.setVariantMetadata(
                variantId: variantId,
                experimentId: experimentId,
                context: sduiContext
            )

            // Initialize state machine if SDUI config available
            if let loadedConfig = config {
                let onEnterAction = sduiContext.initializeFromConfig(loadedConfig)
                if let id = initialSelectionId, let offer = sduiContext.offers.first(where: { $0.id == id }) {
                    sduiContext.selectOffer(offer)
                }

                // Apply state override if provided (e.g., from triggerIAPFirst success)
                if let stateOverride = initialStateOverride {
                    Logger.info(.presentation, "Applying initial state override: \(stateOverride)")
                    sduiContext.setState(stateOverride)
                } else if let onEnterAction = onEnterAction {
                    // Execute onEnter action for initial state (only if no override)
                    Logger.info(.presentation, "Executing onEnter action for initial state: \(sduiContext.currentState)")
                    viewModel.handleSDUIAction(onEnterAction, offer: sduiContext.currentOffer, trigger: .onEnter)
                }
            }

            // Prefill email from developer-provided user attributes if not already set
            if sduiContext.values["email"]?.isEmpty != false,
               let email = entitlementsManager?.userAttributes.email, !email.isEmpty
            {
                sduiContext.values["email"] = email
            }

            #if DEBUG && canImport(SceneKit)
            // `-SDUIDevAutoplay <inputs.json>`: plays a scene flow live, 2D taps included (DEBUG only).
            if let loadedConfig = config, #available(iOS 17.0, *) {
                SDUIDevFlowAutoplay.start(config: loadedConfig, context: sduiContext)
            }
            #endif

            // After the config's initial values are in: it replaces the dictionary.
            viewModel.preparePublisherReward(config: config, context: sduiContext)
            // After the initial state and selection are in, so an initial preload state counts.
            viewModel.startStepsPreload(on: sduiContext)

            // Offer impressions come from the offer row's visibility probe.
            // A featured offer drawn outside a row falls back to its primary
            // creative.
            viewModel.startTimeTracking()
        }
        .onDisappear {
            Logger.info(.presentation, "onDisappear fired")
            viewModel.endStepsPreload()
            // Kept players and clocks belong to this appearance only.
            sduiContext.persisted.clear()
            // The sheet is gone: its persisted scenes go with it (clock, Metal, haptics, textures).
            ScenePersistence.endPresentation(sduiContext.presentationId)

            // A claim shadows the gesture on `decline_reason`, as it did in
            // 1.x, so historical row counts keep their meaning. Otherwise the
            // reason is whatever the result record carries, resolved once.
            viewModel.trackOfferClose(
                reason: viewModel.offerWasClaimed
                    ? .offerClaimed
                    : viewModel.completionHandler.resolvedDismissal
            )
            viewModel.completionHandler.handleOnDisappear()
        }
    }

    private var fallbackContent: some View {
        FallbackOfferSheetView(
            viewModel: viewModel,
            preferredColorScheme: preferredColorScheme,
            isClaimDisabled: !sduiContext.isClaimEnabled,
            onClose: {
                viewModel.completionHandler.stageDismissal(.userTappedClose)
                closeSheet()
            },
            onSafariEvent: viewModel.handleSafariTrackingEvent,
            onSafariDismiss: viewModel.handleSafariDismiss
        )
    }

    // MARK: - SDUI Content

    @available(iOS 17.0, *)
    @ViewBuilder
    private func sduiContent(_ loadedConfig: SDUIConfig) -> some View {
        ZStack(alignment: .top) {
            SDUIElementRenderer(element: loadedConfig.root, context: sduiContext)
        }
        // A cover's root bleeds so its background fills the safe areas, and the content re-insets
        // through `style.safeAreaPadding`; a sheet keeps natural insets. See `SDUIRootSafeAreaModifier`.
        .modifier(SDUIRootSafeAreaModifier(
            respectsSafeArea: loadedConfig.respectsSafeArea ?? true,
            presentationStyle: presentationHost?.contentPresentationStyle ?? loadedConfig.presentationStyle ?? .default
        ))
        // Expose the active Appearance to ViewModifiers (e.g. SDUIBackgroundModifier)
        // so `{"appearance": "accent"}` in variant JSON resolves to the per-app brand color.
        .environment(\.sduiAppearance, sduiContext.appearance)
        // An animation's offer pictures read the sheet's offers, as a `forEach` over offers does.
        .environment(\.sduiAnimationOffers, sduiContext.offers)
        .presentationDetents(detentsForCurrentState(loadedConfig))
        .applyCornerRadius(loadedConfig.cornerRadius)
        .presentationDragIndicator(loadedConfig.showDragIndicator == true ? .visible : .hidden)
        // A state may hold the sheet: no swipe leaves it while that screen shows.
        .interactiveDismissDisabled(!sduiContext.isCurrentStateDismissible)
        .preferredColorScheme(preferredColorScheme)
        .modifier(OfferClaimPresentations(viewModel: viewModel))
        // Rows under the claim screen are not seen; they are checked again when it lifts.
        .environment(\.visibilityProbesPaused, viewModel.claimPreload != nil)
        // Motion holds while nothing is seen: the background, or a browser or claim screen over the sheet.
        .environment(\.sduiMotionPaused, sheetMotionPaused)
        // A transition between screens runs on the sheet's time too, on the context.
        .onAppear { sduiContext.motionPaused = sheetMotionPaused }
        .onChange(of: sheetMotionPaused) { _, paused in sduiContext.motionPaused = paused }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in inBackground = true }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in inBackground = false }
        .onChange(of: sduiContext.currentIndex) { oldValue, newValue in
            viewModel.currentOfferIndex = newValue
            if let newIndex = newValue {
                // Swipe-axis analytics only. Impression-firing is owned
                // by `View.onVisible` on the loaded primary creative.
                viewModel.trackOfferSwipe(from: oldValue, to: newIndex)
            }
        }
    }

    /// Nothing on the sheet is seen: the background, or a browser or claim screen over it.
    private var sheetMotionPaused: Bool {
        inBackground || viewModel.claimPreload != nil || viewModel.safariSheetWrapper != nil || viewModel.safariCoverWrapper != nil
    }

    // MARK: - Landscape Column

    /// A landscape window draws either layout as a centred column; the SDUI one owns its presentation background.
    private var columnModifier: OfferSheetColumnModifier {
        let style = config?.presentationStyle ?? .default
        return OfferSheetColumnModifier(
            background: config == nil ? OfferSheetStyles.backgroundColor : sduiContext.appearance.background,
            presentationBackground: config == nil ? nil : sduiContext.appearance.background,
            isFullScreen: style == .fullScreenCover,
            cornerRadius: config?.cornerRadius ?? OfferSheetStyles.cornerRadius,
            floating: config?.landscapeColumn?.resolved,
            dimsUnder: LandscapeColumnDim.drawsUnder(isFullScreen: style == .fullScreenCover, hasOverlayWindow: hasOverlayWindow),
            insetsBottom: style == .sheet && config?.respectsSafeArea != false,
            insetsByDevice: config?.insetsFullScreenByDevice == true,
            // The same reason Android records for a scrim tap; a held state ignores it, as Android's does.
            onDismiss: {
                sduiContext.systemDismiss {
                    viewModel.completionHandler.stageDismissal(.userTappedClose)
                    closeSheet()
                }
            }
        )
    }

    // MARK: - Context Setup

    private func setupContext() {
        sduiContext.isClaimEnabled = Encore.shared.isClaimEnabled
        viewModel.bind(sduiContext: sduiContext, onDismiss: closeSheet)
        viewModel.routeActions(from: sduiContext)
        // Unstaged, so the sheet reports it as the swipe it is (`swipe_dismiss`).
        if config?.presentationStyle == .fullScreenCover {
            let closeSheet = closeSheet
            sduiContext.onSceneExitSwipe = { closeSheet() }
        }
        sduiContext.onSceneHeld = { [weak viewModel] reason, model in
            viewModel?.trackSceneHeld(reason: reason, sceneId: model.id, sceneLevel: model.level)
        }
        sduiContext.onSceneSessionEnd = { [weak viewModel] summary in viewModel?.trackSceneSession(summary) }
        sduiContext.onOfferVisible = { [weak viewModel] offer, displayIndex, source in
            viewModel?.trackSDUIOfferImpression(offer, displayIndex: displayIndex, surface: source == .scene ? "scene" : nil)
        }
    }

    /// Closes the sheet through whoever presented it.
    private var closeSheet: () -> Void {
        let presentationHost = presentationHost
        let onDismiss = onDismiss ?? {}
        let environmentDismiss = environmentDismiss
        let completionHandler = viewModel.completionHandler
        return {
            guard let presentationHost else {
                environmentDismiss()
                return
            }
            Self.requestDismissal(
                presentationHost: presentationHost,
                completionHandler: completionHandler,
                onDismiss: onDismiss
            )
        }
    }

    private static func requestDismissal(
        presentationHost: OfferSheetPresentationHost,
        completionHandler: SheetDismissHandler,
        onDismiss: () -> Void
    ) {
        switch presentationHost {
        case .managedWindow(.sheet):
            onDismiss()
        case .managedWindow(.fullScreenCover):
            completionHandler.handleImmediate(dismissal: completionHandler.resolvedDismissal)
        case .viewController:
            completionHandler.handleImmediate(dismissal: completionHandler.resolvedDismissal)
            onDismiss()
        }
    }

    // MARK: - Detents

    private func detentsFromConfig(_ config: SDUIConfig) -> Set<PresentationDetent> {
        guard let detents = config.presentationDetents else {
            return [.fraction(0.48), .fraction(0.95)]
        }
        return Set(detents.map { PresentationDetent.fraction($0) })
    }

    private func detentsForCurrentState(_ config: SDUIConfig) -> Set<PresentationDetent> {
        let currentState = sduiContext.currentState

        if let stateDetents = config.stateDetents?[currentState] {
            return Set(stateDetents.map { PresentationDetent.fraction($0) })
        }

        return detentsFromConfig(config)
    }

    // MARK: - Safari Sheet

}

/// The claim's browser and claim screen, shared by the sheet and embedded offer rows: one wrapper is set at a time.
@available(iOS 17.0, *)
struct OfferClaimPresentations: ViewModifier {
    @ObservedObject var viewModel: OfferSheetViewModel

    func body(content: Content) -> some View {
        content
            // Only one wrapper is ever set: the sheet is `.inAppSheet`; the cover is `.inAppBrowser` and the
            // `.external` fallback. Both dismiss through `handleSafariDismiss()`, so the grant is identical.
            .sheet(item: $viewModel.safariSheetWrapper) { wrapper in
                safariSheet(for: wrapper)
            }
            .fullScreenCover(item: $viewModel.safariCoverWrapper) { wrapper in
                safariCover(for: wrapper)
            }
            // `.inAppPreload`: claim screen, hidden web view, then the in-app browser.
            // The two × are the exits; any other disappearance is settled the same way.
            .fullScreenCover(item: $viewModel.claimPreload) { controller in
                ClaimPreloadCover(
                    controller: controller,
                    strings: viewModel.offerContext.strings,
                    onClose: { viewModel.handleClaimPreloadClosed() },
                    onEscape: { viewModel.handleClaimPreloadEscaped() }
                )
                .preferredColorScheme(.light)
                // A cover is its own presentation: carry the served direction into it.
                .modifier(ServedLayoutDirectionModifier(locale: viewModel.offerContext.servedLocale))
                .interactiveDismissDisabled()
                .onDisappear { viewModel.handleClaimPreloadDisappeared(controller) }
            }
    }

    /// Old/default in-app Safari, presented via `.sheet` at a `0.95` detent with
    /// a visible drag indicator, as the pre-redesign control did. Dismiss routes through `handleSafariDismiss()` to grant +
    /// transition.
    @available(iOS 17.0, *)
    private func safariSheet(for wrapper: SafariURLWrapper) -> some View {
        SafariView(url: wrapper.url) { event in
            viewModel.handleSafariTrackingEvent(event)
        }
        .presentationDetents([.fraction(0.95)])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(OfferSheetStyles.safariCornerRadius)
        .interactiveDismissDisabled(false)
        .onDisappear {
            Logger.info(.presentation, "Safari dismissed")
            viewModel.handleSafariDismiss()
        }
    }

    /// Opt-in (`.inAppBrowser`) in-app Safari, presented via `.fullScreenCover`
    /// so the browser covers the whole screen (no detent / drag indicator).
    /// Dismiss still routes through `handleSafariDismiss()` to grant + transition.
    @available(iOS 17.0, *)
    private func safariCover(for wrapper: SafariURLWrapper) -> some View {
        SafariView(url: wrapper.url) { event in
            viewModel.handleSafariTrackingEvent(event)
        }
        .ignoresSafeArea()
        .interactiveDismissDisabled(false)
        .onDisappear {
            Logger.info("✅ Safari dismissed")
            viewModel.handleSafariDismiss()
        }
    }
}

// MARK: - View Extensions

@available(iOS 17.0, *)
private extension View {
    @ViewBuilder
    func applyCornerRadius(_ radius: CGFloat?) -> some View {
        if let radius = radius {
            self.presentationCornerRadius(radius)
        } else {
            self
        }
    }
}

// MARK: - Preview

@available(iOS 17.0, *)
#Preview {
    Color.clear
        .sheet(isPresented: .constant(true)) {
            Text(verbatim: "Offer Sheet Preview")
        }
}
