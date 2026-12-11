// The UIKit twin of EncoreOfferRows: the same rows in a UIView whose intrinsic height follows them, for a
// stack view, a table or collection cell, or Auto Layout.

import SwiftUI
import UIKit

/// ``EncoreOfferRows`` as a UIView. Its intrinsic height is the rows' height; ``onHeightChange`` fires when it
/// changes, so a table can call `performBatchUpdates` as it does for a trigger's height.
@MainActor
public final class EncoreOfferRowsView: UIView {
    private let host: UIHostingController<AnyView>
    private var rows: EncoreOfferRows
    private var height: CGFloat = 0

    public var onResult: ((EncoreOfferRows.Outcome) -> Void)? { didSet { render() } }
    public var onHeightChange: ((CGFloat) -> Void)?

    /// A dropdown's open state. Setting it opens or closes the rows from your own control; the header changes it too.
    public var expanded: Bool {
        get { isExpanded }
        set {
            guard !bound || newValue != isExpanded else { return }
            bound = true
            isExpanded = newValue
            render()
        }
    }

    /// Called when the rows open or close by our header, or when an open that waited on a search lands.
    public var onExpandedChange: ((Bool) -> Void)? { didSet { bound = true; render() } }

    private var isExpanded = false
    /// The rows last handed to SwiftUI, binding included.
    private(set) var hosted: EncoreOfferRows
    /// The host or the user set the open state: `configure` stops applying `initiallyExpanded`, and a headerless dropdown can open.
    private var bound = false

    public init(placement: String) {
        rows = EncoreOfferRows(placement: placement)
        hosted = rows
        host = UIHostingController(rootView: AnyView(EmptyView()))
        super.init(frame: .zero)
        host.view.backgroundColor = .clear
        if #available(iOS 16.4, *) { host.safeAreaRegions = [] }
        host.view.translatesAutoresizingMaskIntoConstraints = false
        // Our intrinsic height is the final one; the hosted view's own follows the open spring a frame at a time.
        host.view.setContentHuggingPriority(.init(1), for: .vertical)
        host.view.setContentCompressionResistancePriority(.init(1), for: .vertical)
        addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: topAnchor),
            host.view.bottomAnchor.constraint(equalTo: bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Applies the same options as the SwiftUI modifiers, for example `view.configure { $0.maxVisibleRows(2) }`.
    public func configure(_ change: (EncoreOfferRows) -> EncoreOfferRows) {
        rows = change(rows)
        if !bound { isExpanded = rows.options.initiallyExpanded }
        render()
    }

    /// The hosting controller joins the nearest view controller, so a sheet or browser the rows open can present.
    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else {
            host.willMove(toParent: nil)
            host.removeFromParent()
            return
        }
        var responder: UIResponder? = next
        while let current = responder, !(current is UIViewController) { responder = current.next }
        guard let parent = responder as? UIViewController, host.parent !== parent else { return }
        host.removeFromParent()
        parent.addChild(host)
        host.didMove(toParent: parent)
    }

    public override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: height) }

    private func render() {
        let onResult = onResult
        var rows = rows
        if Self.passesBinding(display: rows.options.display, bound: bound) {
            rows.options.expanded = Binding(
                get: { [weak self] in self?.isExpanded ?? false },
                set: { [weak self] next in
                    guard let self, next != self.isExpanded else { return }
                    // The user opened or closed it, so a later `configure` keeps their state.
                    self.bound = true
                    self.isExpanded = next
                    self.onExpandedChange?(next)
                })
        }
        hosted = rows
        host.rootView = AnyView(
            rows
                .onResult { outcome in onResult?(outcome) }
                .onHeightChange { [weak self] next in self?.heightChanged(next) }
        )
    }

    /// Every dropdown gets the binding, because `expanded` is always there for the host: a headerless one configured
    /// before the host first sets it would otherwise resolve to inline when it mounts.
    static func passesBinding(display: EncoreOfferRows.Display, bound: Bool) -> Bool {
        bound || display != .inline
    }

    private func heightChanged(_ next: CGFloat) {
        guard abs(next - height) > 0.5 else { return }
        height = next
        invalidateIntrinsicContentSize()
        // After SwiftUI's update: a table that re-sizes its cells inside it reads the old height.
        DispatchQueue.main.async { [weak self] in self?.onHeightChange?(next) }
    }
}
