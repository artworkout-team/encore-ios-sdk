// The spinner a scene shows while its load beat runs, so a cold load never reads as a blank screen.
// Core Animation drives it on the render server, so it keeps turning while SceneKit compiles on the main thread.

#if canImport(UIKit)
import UIKit

final class SceneLoadingIndicator: UIView {
    /// Shown only past this delay: a warm load attaches first and never flashes a spinner.
    static let appearDelay: TimeInterval = 0.15
    static let diameter: CGFloat = 34
    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()

    init(tint: UIColor) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = .clear
        for (layer, color, end) in [(track, tint.withAlphaComponent(0.22), 1.0), (arc, tint, 0.28)] {
            layer.fillColor = UIColor.clear.cgColor
            layer.strokeColor = color.cgColor
            layer.lineWidth = 3.5
            layer.lineCap = .round
            layer.strokeEnd = end
            self.layer.addSublayer(layer)
        }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = 2 * Double.pi
        spin.duration = 0.9
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        arc.add(spin, forKey: "spin")
        alpha = 0
        UIView.animate(withDuration: 0.2, delay: Self.appearDelay, options: [.allowUserInteraction]) { self.alpha = 1 }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let d = Self.diameter
        let frame = CGRect(x: bounds.midX - d / 2, y: bounds.midY - d / 2, width: d, height: d)
        let path = UIBezierPath(ovalIn: CGRect(origin: .zero, size: frame.size).insetBy(dx: 1.75, dy: 1.75)).cgPath
        for layer in [track, arc] {
            layer.frame = frame
            layer.path = path
        }
    }

    /// Fades out from wherever it shows now and removes itself; dismissed inside the appear delay it never shows.
    func dismiss() {
        // The model alpha is already 1 while the fade-in waits: start from what is on screen, or a warm load flashes.
        let shown = CGFloat(layer.presentation()?.opacity ?? 0)
        layer.removeAllAnimations()
        alpha = shown
        guard shown > 0.01 else { return removeFromSuperview() }
        UIView.animate(withDuration: 0.15, animations: { self.alpha = 0 }, completion: { _ in self.removeFromSuperview() })
    }
}
#endif
