// Embedded offer rows: the user's reward sheet variant's offer block, drawn inside the host's own layout,
// running the sheet's offer session there. See docs/architecture/embedded-offer-rows.md.

import Combine
import SwiftUI
import UIKit

/// The offers of the user's reward sheet variant, as rows in your own screen: a list stays a list and a
/// grid stays a grid. Capped at 3 rows plus a peek by default, scrolling inside and handing the scroll back
/// to your page at its edges. Draws nothing (zero height) when there are no offers. Never throws.
public struct EncoreOfferRows: View {
    /// What happens when the rows are taller than the cap.
    public enum Overflow: Equatable, Sendable {
        /// The rows scroll inside the cap (default).
        case scroll
        /// The first rows, then a "See all (N)" row.
        case seeAll(SeeAll)
        /// No cap: the rows take their full height and your page scrolls them.
        case grow

        public enum SeeAll: Equatable, Sendable {
            /// The view grows to its full height in place.
            case expandInPlace
            /// The offer sheet opens on the same presentation.
            case openSheet
        }
    }

    /// Each row's or card's container. `.automatic` draws it as the variant and skin style it.
    public enum RowContainer: Equatable, Sendable {
        /// No card: the rows sit on your background.
        case transparent
        /// The variant's card.
        case filled
        /// As the variant and skin style it (filled today).
        case automatic
    }

    /// How a grid block draws (D-13): as the variant's grid, or as one horizontal row of cards.
    public enum GridStyle: Equatable, Sendable {
        /// The variant's grid.
        case grid
        /// One horizontal row of cards, each 1 / 2.4 of the slot wide.
        case carousel
    }

    /// The rows always shown (default), or behind a dropdown whose open state the SDK owns.
    public enum Display: Equatable, Sendable {
        /// Always shown; an `expanded` binding is ignored.
        case inline
        /// Closed until opened, by our header or by your own control through `expanded`.
        case dropdown(header: Header)

        /// What a dropdown draws of ours while closed.
        public enum Header: Equatable, Sendable {
            /// One line: the title, the offer count and a chevron. It toggles the rows.
            case `default`
            /// Nothing of ours while closed: your control opens it through the `expanded` binding.
            case none
        }
    }

    /// What the rows report.
    public enum Outcome: Sendable {
        /// A claim from the rows, or from a sheet they opened.
        case claimed(ClaimedOffer)
        /// The variant's flow continues in the offer sheet.
        case openedSheet
        /// The offer search failed; the rows draw nothing.
        case failed(EncoreError)
    }

    let placement: String
    var options = EncoreOfferRowsOptions()

    /// `placement` is your label for this spot, as on `Encore.placement(_:)`. Bind `expanded` to open and close a
    /// ``Display/dropdown(header:)`` from your own control; the header writes it back.
    public init(placement: String, expanded: Binding<Bool>? = nil) {
        self.placement = placement
        options.expanded = expanded
    }

    public var body: some View {
        if #available(iOS 17.0, *) {
            OfferRowsBody(placement: placement, options: options)
        } else {
            Color.clear.frame(height: 0)
        }
    }

    /// Whole rows shown before the rest scroll; a fraction sets the peek of the next row (0.3 to 0.6). Default 3.
    public func maxVisibleRows(_ rows: Double) -> Self { with { $0.maxVisibleRows = rows } }

    /// A height cap in points; the smaller of this and ``maxVisibleRows(_:)`` wins.
    public func maxHeight(_ height: CGFloat?) -> Self { with { $0.maxHeight = height } }

    /// What happens past the cap: scroll inside (default), a "See all" row, or full height.
    public func overflow(_ overflow: Overflow) -> Self { with { $0.overflow = overflow } }

    /// Transparent rows blend into your screen; filled rows keep the variant's card. Default `.automatic`.
    public func rowContainer(_ container: RowContainer) -> Self { with { $0.rowContainer = container } }

    /// Draws the rows in this scheme instead of the one your view hierarchy passes down.
    public func colorScheme(_ scheme: ColorScheme?) -> Self { with { $0.colorScheme = scheme } }

    /// Your screen's colour behind the rows: transparent rows whose text would read under 4.5:1 on it draw filled.
    public func hostBackground(_ color: UIColor?) -> Self { with { $0.hostBackground = color } }

    /// A grid block as the variant's grid (default) or as one horizontal row of cards.
    public func gridStyle(_ style: GridStyle) -> Self { with { $0.gridStyle = style } }

    /// Your prize on these offers, as `placement(_:).publisherReward(_:)`.
    public func publisherReward(_ reward: PublisherReward?) -> Self { with { $0.publisherReward = reward } }

    /// Your colours for the rows, as on the sheet.
    public func appearance(_ appearance: AppearanceConfig?) -> Self { with { $0.appearance = appearance } }

    /// Inline (default), or behind a dropdown that starts closed. The mode is read once, when the view first appears.
    public func display(_ display: Display) -> Self { with { $0.display = display } }

    /// The dropdown header's title. Default "Offers".
    public func headerTitle(_ title: String?) -> Self { with { $0.headerTitle = title } }

    /// A dropdown with no `expanded` binding starts open.
    public func initiallyExpanded(_ expanded: Bool = true) -> Self { with { $0.initiallyExpanded = expanded } }

    /// Called on a claim, when the rows open the sheet, and when the offer search fails.
    public func onResult(_ handler: @escaping (Outcome) -> Void) -> Self { with { $0.onResult = handler } }

    /// Reports the view's height as it changes, for a host that sizes a cell or a container by hand.
    public func onHeightChange(_ handler: @escaping (CGFloat) -> Void) -> Self { with { $0.onHeightChange = handler } }

    private func with(_ change: (inout EncoreOfferRowsOptions) -> Void) -> Self {
        var copy = self
        change(&copy.options)
        return copy
    }
}

/// The mount's options, as the modifiers set them.
struct EncoreOfferRowsOptions {
    var maxVisibleRows: Double = 3
    var maxHeight: CGFloat?
    var overflow: EncoreOfferRows.Overflow = .scroll
    var rowContainer: EncoreOfferRows.RowContainer = .automatic
    var colorScheme: ColorScheme?
    var hostBackground: UIColor?
    var gridStyle: EncoreOfferRows.GridStyle = .grid
    var publisherReward: PublisherReward?
    var appearance: AppearanceConfig?
    var onResult: ((EncoreOfferRows.Outcome) -> Void)?
    var onHeightChange: ((CGFloat) -> Void)?
    /// Inline, or a dropdown with or without our header.
    var display: EncoreOfferRows.Display = .inline
    /// The header's title; nil draws "Offers".
    var headerTitle: String?
    /// A dropdown with no binding starts open.
    var initiallyExpanded = false
    /// The host's open state; nil when the host does not drive it.
    var expanded: Binding<Bool>?
}

// MARK: - Body

@available(iOS 17.0, *)
private struct OfferRowsBody: View {
    let placement: String
    let options: EncoreOfferRowsOptions
    @StateObject private var model: OfferRowsModel
    @State private var content: CGFloat = 0
    @State private var rows: [OfferRowsSizing.Row] = []
    /// "See all (N)" grew the rows to full height.
    @State private var seeAllOpen = false
    @State private var headerHeight: CGFloat = OfferRowsHeader.minHeight
    @Environment(\.colorScheme) private var hostScheme

    init(placement: String, options: EncoreOfferRowsOptions) {
        self.placement = placement
        self.options = options
        _model = StateObject(wrappedValue: OfferRowsModel(placement: placement, options: options))
    }

    var body: some View {
        // The host may hand new options (a new onResult) to a mounted view; the model reads them on each event.
        let _ = sync()
        Group {
            switch model.phase {
            case .loading, .empty:
                Color.clear.frame(height: 0)
            case .ready(let session):
                ready(session)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear(perform: start)
        .onChange(of: height) { _, next in options.onHeightChange?(next) }
        .onChange(of: options.expanded?.wrappedValue) { _, next in
            guard let next, next != model.target else { return }
            model.setExpanded(next, source: .host)
        }
        .onChange(of: presentationId) { _, _ in seeAllOpen = false }
        .onChange(of: model.target) { _, next in
            // Our header, or an expand that landed: the host's binding follows.
            if let binding = options.expanded, binding.wrappedValue != next { binding.wrappedValue = next }
        }
        // A new scheme, row container, host background or grid style redraws the block, without a new search.
        .onChange(of: model.inputs) { _, _ in model.redraw() }
    }

    private func sync() {
        model.options = options
        model.onResult = options.onResult
        model.resolveScheme = scheme
    }

    private func start() {
        sync()
        model.loadIfNeeded()
    }

    private var scheme: ColorScheme { options.colorScheme ?? hostScheme }

    private var presentationId: String? {
        if case .ready(let session) = model.phase { return session.presentationId }
        return nil
    }

    private var layout: OfferRowsSizing.Layout {
        guard content > 0 else { return .init(height: 1, scrolls: false) }
        if seeAllOpen { return .init(height: content, scrolls: false) }
        return OfferRowsSizing.layout(content: content, rows: rows, maxVisibleRows: options.maxVisibleRows,
                                      maxHeight: options.maxHeight, overflow: options.overflow)
    }

    private var height: CGFloat {
        guard case .ready = model.phase else { return 0 }
        return (showsHeader ? headerHeight : 0) + (model.expanded ? rowsHeight : 0)
    }

    private var rowsHeight: CGFloat { layout.height + (showsSeeAll ? 44 : 0) }

    private var showsSeeAll: Bool { layout.seeAllCut != nil && !seeAllOpen }

    private var showsHeader: Bool { model.display == .dropdown(header: true) }

    @ViewBuilder
    private func ready(_ session: OfferRowsModel.Session) -> some View {
        VStack(spacing: 0) {
            if showsHeader {
                OfferRowsHeader(title: options.headerTitle, count: session.shownCount, strings: session.offerContext.strings,
                                expanded: model.target,
                                style: session.headerStyle, transparent: session.transparent) {
                    model.setExpanded(!model.target, source: .header)
                }
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { headerHeight = $0 }
            }
            rowsBody(session)
                // Closed rows keep their scroll position but draw nothing, take no probe or tap, and leave the
                // accessibility tree. `clipped()` clips drawing only, so the overflow would still take taps.
                .frame(height: model.expanded ? rowsHeight : 0, alignment: .top)
                .clipped()
                .allowsHitTesting(model.expanded)
                .accessibilityHidden(!model.expanded)
        }
        .environment(\.colorScheme, scheme)
        .accessibilityIdentifier("encore_offer_rows")
        // A claim's in-app browser or claim screen, as over the sheet.
        .modifier(OfferClaimPresentations(viewModel: session.viewModel))
        .sheet(item: $model.sheetRequest) { request in
            OfferSheetView(
                offerResponse: session.response, userId: session.userId, presentationId: session.presentationId,
                placementId: placement, placementLabel: model.placementLabel, offerContext: session.offerContext,
                initialStateOverride: request.state, layout: session.sheetLayout, hasOverlayWindow: false,
                initialSelectionId: request.selectedOfferId,
                onCompletion: { result in
                    if case .success(let presentation) = result, let claim = presentation.advertiser?.claimedOffer {
                        options.onResult?(.claimed(claim))
                    }
                })
        }
    }

    @ViewBuilder
    private func rowsBody(_ session: OfferRowsModel.Session) -> some View {
        VStack(spacing: 0) {
            OfferRowsScrollHost(session: session, scrolls: layout.scrolls, clip: model.clip, scheme: options.colorScheme) { height, frames in
                content = height
                rows = OfferRowsSizing.rows(frames)
            }
            .frame(height: layout.height)
            // A new presentation starts at the top.
            .id(session.presentationId)
            if showsSeeAll {
                Button {
                    if case .seeAll(.openSheet) = options.overflow {
                        model.openSheet(state: nil, selectedOfferId: nil)
                    } else {
                        seeAllOpen = true
                        model.seeAllExpanded()
                    }
                } label: {
                    Text(session.offerContext.strings[.offerRowsSeeAll].replacingOccurrences(of: "${count}", with: "\(session.shownCount)"))
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityIdentifier("encore_offer_rows_see_all")
            }
        }
    }
}

/// The hosted rows' visible part, published to their impression probes.
@MainActor
final class OfferRowsClip: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    @DirectPublished var rect: CGRect = .zero
    /// Closed, or still opening: no row counts.
    @DirectPublished var paused = false
}

// MARK: - UIKit host

@available(iOS 17.0, *)
private struct OfferRowsScrollHost: UIViewRepresentable {
    let session: OfferRowsModel.Session
    let scrolls: Bool
    let clip: OfferRowsClip
    let scheme: ColorScheme?
    let onMeasure: (CGFloat, [CGRect]) -> Void

    func makeUIView(context: Context) -> OfferRowsScrollContainer {
        let container = OfferRowsScrollContainer()
        let host = UIHostingController(rootView: hosted)
        host.sizingOptions = .intrinsicContentSize
        host.safeAreaRegions = []
        container.host(host.view)
        container.onClipChange = { [weak clip] rect in
            guard let clip, clip.rect != rect else { return }
            clip.rect = rect
        }
        context.coordinator.host = host
        return container
    }

    func updateUIView(_ container: OfferRowsScrollContainer, context: Context) {
        container.scrolls = scrolls
        context.coordinator.host?.rootView = hosted
        context.coordinator.host?.overrideUserInterfaceStyle = scheme.map { $0 == .dark ? .dark : .light } ?? .unspecified
        // After this update: the clip is published state, which a view update must not change.
        DispatchQueue.main.async { [weak container] in container?.refreshClip() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var host: UIHostingController<OfferRowsHostedContent>?
    }

    private var hosted: OfferRowsHostedContent {
        OfferRowsHostedContent(session: session, clip: clip, onMeasure: onMeasure)
    }
}

/// The block itself, in the rows' own coordinate space, which the cap and the probe measure in.
@available(iOS 17.0, *)
struct OfferRowsHostedContent: View {
    static let space = "encoreOfferRows"
    let session: OfferRowsModel.Session
    @ObservedObject var clip: OfferRowsClip
    let onMeasure: (CGFloat, [CGRect]) -> Void
    @State private var frames: [String: CGRect] = [:]
    @State private var height: CGFloat = 0

    var body: some View {
        SDUIElementRenderer(element: session.config.root, context: session.context)
            .environment(\.sduiAppearance, session.context.appearance)
            .environment(\.sduiAnimationOffers, session.context.offers)
            .environment(\.sduiOfferRowsSpace, Self.space)
            .environment(\.visibilityClip, VisibilityClip(space: Self.space, rect: clip.rect))
            .environment(\.visibilityProbesPaused, clip.paused)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .top)
            .coordinateSpace(.named(Self.space))
            .background(GeometryReader { proxy in
                Color.clear
                    .onAppear { measured(height: proxy.size.height) }
                    .onChange(of: proxy.size.height) { _, next in measured(height: next) }
            })
            .onPreferenceChange(OfferRowFramesKey.self) { next in
                frames = next
                onMeasure(height, Array(next.values))
            }
    }

    private func measured(height next: CGFloat) {
        height = next
        onMeasure(next, Array(frames.values))
    }
}
