//
//  OfferSheetContainer.swift
//  Encore
//
//  SwiftUI container that hosts the offer sheet and manages presentation states.
//  Renamed from OfferSheetPresenter to avoid confusion with OfferPresenter.
//

import SwiftUI

enum OfferSheetPresentationHost {
    case managedWindow(SDUIPresentationStyle)
    case viewController

    var contentPresentationStyle: SDUIPresentationStyle {
        switch self {
        case .managedWindow(let presentationStyle): return presentationStyle
        case .viewController: return .fullScreenCover
        }
    }

    var rendersContentDirectly: Bool {
        switch self {
        case .managedWindow(.sheet): return false
        case .managedWindow(.fullScreenCover), .viewController: return true
        }
    }

}

/// Container view that hosts the offer sheet presentation flow.
///
/// This is a pure SwiftUI view with no UIKit dependencies. Its host owns the
/// surrounding window or view-controller navigation.
@available(iOS 17.0, *)
struct OfferSheetContainer: View {
    
    // MARK: - Presentation State
    
    enum PresentationState: Identifiable {
        case offers

        var id: String { "offers" }
    }
    
    // MARK: - Properties
    
    let offerResponse: OfferResponse
    let userId: String
    let presentationId: String
    let placementId: String
    /// Publisher-chosen label, or nil when the placement id was auto-generated.
    /// The only placement value stamped on this presentation's analytics.
    let placementLabel: String?
    let offerContext: OfferContext
    /// The layout and variant resolved with the presentation style, for the whole presentation.
    var layout: PresentationLayout? = nil

    /// True in our own overlay window; false in a publisher's host controller, which dims only itself.
    var hasOverlayWindow: Bool = true
    let initialStateOverride: String?
    /// True when the IAP-first flow completed a real purchase before this
    /// sheet appeared — staged as the `.purchased` result floor.
    var initiallyPurchased: Bool = false
    let presentationHost: OfferSheetPresentationHost
    let onDismissRequest: () -> Void
    let onCompletion: (Result<PresentationResult, EncoreError>) -> Void
    
    @State private var presentationState: PresentationState?
    
    // MARK: - Body
    
    var body: some View {
        presentationRoot
            .onAppear {
                // iOS 17 does not present a sheet whose item is already
                // non-nil before the hosting view joins a window. Trigger the
                // first presentation only after the container is attached.
                guard presentationState == nil else { return }
                presentationState = .offers
            }
            .onDisappear {
                // Coordinator's complete() owns cleanup.
                #if DEBUG
                if PresentationWindow.isPresented {
                    Logger.warn(.presentation, "Window still present after onDisappear")
                }
                #endif
            }
    }

    @ViewBuilder
    private var presentationRoot: some View {
        if presentationHost.rendersContentDirectly {
            ZStack {
                columnDim
                if let presentationState {
                    presentationContent(for: presentationState)
                }
            }
        } else {
            sheetContainer
        }
    }

    private var sheetContainer: some View {
        columnDim
            .sheet(item: $presentationState) { state in
                presentationContent(for: state)
            }
    }

    /// The dim beside a landscape column; clear everywhere else.
    private var columnDim: some View {
        LandscapeColumnDim(
            isFullScreen: presentationHost.contentPresentationStyle == .fullScreenCover,
            isPresented: presentationState != nil,
            floating: layout?.config?.landscapeColumn?.resolved,
            hasOverlayWindow: hasOverlayWindow
        )
    }
    
    // MARK: - Presentation Content
    
    @ViewBuilder
    private func presentationContent(for state: PresentationState) -> some View {
        switch state {
        case .offers:
            OfferSheetView(
                offerResponse: offerResponse,
                userId: userId,
                presentationId: presentationId,
                placementId: placementId,
                placementLabel: placementLabel,
                offerContext: offerContext,
                initialStateOverride: initialStateOverride,
                initiallyPurchased: initiallyPurchased,
                layout: layout,
                presentationHost: presentationHost,
                onDismiss: {
                    switch presentationHost {
                    case .managedWindow(.sheet):
                        presentationState = nil
                    case .managedWindow(.fullScreenCover):
                        break
                    case .viewController:
                        onDismissRequest()
                    }
                },
                hasOverlayWindow: hasOverlayWindow,
                onCompletion: { result in
                    handleOfferSheetCompletion(result)
                }
            )
            // Direction follows the copy, not the host: a host not localized
            // for Arabic would otherwise lay served Arabic out left-to-right.
            .modifier(ServedLayoutDirectionModifier(locale: offerContext.servedLocale))
            // No global safe-area ignore here. Safe-area policy is owned by the
            // SDUI root in OfferSheetView (SDUIRootSafeAreaModifier): on
            // fullScreenCover the root bleeds so a full-bleed background fills
            // all four safe areas, and the CONTENT re-insets itself via the
            // per-element `style.safeAreaPadding`; on sheet, natural behavior is
            // kept. `respectsSafeArea: false` opts the whole tree out.
        }
    }
    
    // MARK: - Handlers
    
    private func handleOfferSheetCompletion(_ result: Result<PresentationResult, EncoreError>) {
        onCompletion(result)
    }
}
