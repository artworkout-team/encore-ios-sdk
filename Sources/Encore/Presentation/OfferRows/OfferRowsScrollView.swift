// The rows' inner scroll: our own UIScrollView hosting the SwiftUI rows, so it can stay out of a drag at
// its edge, hand the rest of a drag to the host's scroll, never bounce, and fade only while more is below.
// Why this shape, and what the spike measured: docs/architecture/embedded-offer-rows.md#scroll-hand-off.

import SwiftUI
import UIKit

/// Hands what it cannot scroll of a drag to the nearest ancestor scroll view, mid-drag.
final class OfferRowsScrollView: UIScrollView {
    private weak var ancestor: UIScrollView?
    private var ancestorObservation: NSKeyValueObservation?
    private var lastFingerY: CGFloat = 0
    private var lastOffsetY: CGFloat = 0
    /// The host scrolled, or this did: the clip the impression probe reads must be measured again.
    var onGeometryChange: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        bounces = false
        alwaysBounceVertical = false
        showsHorizontalScrollIndicator = false
        clipsToBounds = true
        backgroundColor = .clear
        panGestureRecognizer.addTarget(self, action: #selector(handlePan(_:)))
    }

    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        var view = superview
        while let node = view, !(node is UIScrollView) { view = node.superview }
        let found = view as? UIScrollView
        if found !== ancestor {
            ancestor = found
            ancestorObservation = found?.observe(\.contentOffset, options: []) { [weak self] _, _ in
                MainDelivery.run { self?.onGeometryChange?() }
            }
        }
        onGeometryChange?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        onGeometryChange?()
    }

    private var maxOffsetY: CGFloat { max(0, contentSize.height - bounds.height) }
    var isAtTop: Bool { contentOffset.y <= 0.5 }
    var isAtBottom: Bool { contentOffset.y >= maxOffsetY - 0.5 }

    /// A vertical drag past an edge this list already sits at is the page's from its first touch.
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === panGestureRecognizer else { return super.gestureRecognizerShouldBegin(gesture) }
        let velocity = panGestureRecognizer.velocity(in: self)
        if Self.yieldsDrag(velocityY: velocity.y, velocityX: velocity.x, atTop: isAtTop, atBottom: isAtBottom) { return false }
        return super.gestureRecognizerShouldBegin(gesture)
    }

    static func yieldsDrag(velocityY: CGFloat, velocityX: CGFloat, atTop: Bool, atBottom: Bool) -> Bool {
        guard abs(velocityY) > abs(velocityX) else { return false }
        return (velocityY > 0 && atTop) || (velocityY < 0 && atBottom)
    }

    /// Runs after UIScrollView's own pan target: what this list did not consume of the delta moves the page.
    /// Driven here rather than by recognising with the page's pan, whose own fling resumed from its held
    /// translation on lift (the spike).
    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        let fingerY = pan.location(in: nil).y
        switch pan.state {
        case .began:
            lastFingerY = fingerY
            lastOffsetY = contentOffset.y
        case .changed:
            let leftover = Self.leftover(wanted: lastFingerY - fingerY, consumed: contentOffset.y - lastOffsetY)
            if let ancestor, abs(leftover) > 0.01 {
                let minY = -ancestor.adjustedContentInset.top
                let maxY = max(minY, ancestor.contentSize.height - ancestor.bounds.height + ancestor.adjustedContentInset.bottom)
                ancestor.contentOffset.y = min(max(ancestor.contentOffset.y + leftover, minY), maxY)
            }
            lastFingerY = fingerY
            lastOffsetY = contentOffset.y
        default:
            break
        }
    }

    static func leftover(wanted: CGFloat, consumed: CGFloat) -> CGFloat { wanted - consumed }
}

/// The rows view's UIKit side: the scroll view, the hosted rows, and the bottom fade mask.
final class OfferRowsScrollContainer: UIView, UIScrollViewDelegate {
    let scrollView = OfferRowsScrollView()
    private let fade = CAGradientLayer()
    static let fadeHeight: CGFloat = 24
    /// The scroll is on: the content is taller than the slot.
    var scrolls = false {
        didSet {
            scrollView.isScrollEnabled = scrolls
            if !scrolls { scrollView.contentOffset = .zero }
            updateFade()
        }
    }
    var onClipChange: ((CGRect) -> Void)?
    private weak var hosted: UIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = true
        scrollView.delegate = self
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        fade.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        scrollView.onGeometryChange = { [weak self] in self?.reportClip() }
    }

    required init?(coder: NSCoder) { nil }

    func host(_ view: UIView) {
        hosted?.removeFromSuperview()
        hosted = view
        view.backgroundColor = .clear
        view.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            view.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            view.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
        ])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateFade()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateFade()
        reportClip()
    }

    /// An alpha mask, not a colour: a transparent container sits on a background we do not know.
    private func updateFade() {
        guard scrolls, !scrollView.isAtBottom, bounds.height > Self.fadeHeight * 2 else {
            layer.mask = nil
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        let start = NSNumber(value: Double((bounds.height - Self.fadeHeight) / bounds.height))
        fade.locations = [0, start, 1]
        layer.mask = fade
        CATransaction.commit()
    }

    /// What of the rows the user sees, in the hosted rows' own coordinates.
    private func reportClip() {
        guard let hosted else { return }
        var rect = TriggerVisibility.visibleRect(of: scrollView)
        if rect.isNull || TriggerCoverage.isCovered(self) { rect = .zero } else { rect = hosted.convert(rect, from: nil) }
        onClipChange?(rect)
    }

    func refreshClip() { reportClip() }
}
