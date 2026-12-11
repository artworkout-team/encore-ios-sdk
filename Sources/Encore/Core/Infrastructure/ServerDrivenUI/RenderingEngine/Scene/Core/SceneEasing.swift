// Scene easing curves, exactly per scene-v1 §2. Android implements the same arithmetic,
// so every constant and iteration count here is part of the parity contract.

import Foundation

/// One easing curve. `value(_:)` maps segment progress u in [0, 1] to eased progress (may overshoot).
enum SceneEase: Equatable, Sendable {
    case linear
    case step
    case bezier(Double, Double, Double, Double)
    case spring(response: Double, damping: Double)
    case backOut(Double)

    static let easeIn = SceneEase.bezier(0.42, 0, 1, 1)
    static let easeOut = SceneEase.bezier(0, 0, 0.58, 1)
    static let easeInOut = SceneEase.bezier(0.42, 0, 0.58, 1)
    static let micro = SceneEase.bezier(0, 0, 0.58, 1)
    static let exit = SceneEase.bezier(0.5, 0, 0.75, 0)
    static let enter = SceneEase.spring(response: 0.42, damping: 0.78)
    static let emphasis = SceneEase.spring(response: 0.55, damping: 0.62)

    /// The named tokens of §2.
    static func named(_ name: String) -> SceneEase? {
        switch name {
        case "linear": return .linear
        case "step": return .step
        case "easeIn": return .easeIn
        case "easeOut": return .easeOut
        case "easeInOut": return .easeInOut
        case "micro": return .micro
        case "exit": return .exit
        case "enter": return .enter
        case "emphasis": return .emphasis
        default: return nil
        }
    }

    func value(_ rawU: Double) -> Double {
        let u = rawU.isFinite ? min(max(rawU, 0), 1) : 0
        switch self {
        case .linear:
            return u
        case .step:
            return u < 1 ? 0 : 1
        case let .bezier(x1, y1, x2, y2):
            if u <= 0 { return 0 }
            if u >= 1 { return 1 }
            let t = Self.solveBezierT(u, x1, x2)
            return Self.bezierComponent(t, y1, y2)
        case let .spring(response, damping):
            if u >= 1 { return 1 }
            return Self.springStep(u, response: response, damping: damping)
        case .backOut(let s):
            let v = u - 1
            return 1 + (s + 1) * v * v * v + s * v * v
        }
    }

    // MARK: - Bezier

    private static func bezierComponent(_ t: Double, _ p1: Double, _ p2: Double) -> Double {
        let mt = 1 - t
        return 3 * mt * mt * t * p1 + 3 * mt * t * t * p2 + t * t * t
    }

    private static func bezierDerivative(_ t: Double, _ p1: Double, _ p2: Double) -> Double {
        let mt = 1 - t
        return 3 * mt * mt * p1 + 6 * mt * t * (p2 - p1) + 3 * t * t * (1 - p2)
    }

    /// Newton from t = u for 8 iterations (stop when |x(t) − u| < 1e-7); bisection when the slope is flat.
    static func solveBezierT(_ u: Double, _ x1: Double, _ x2: Double) -> Double {
        var t = u
        for _ in 0..<8 {
            let dx = bezierComponent(t, x1, x2) - u
            if abs(dx) < 1e-7 { return t }
            let d = bezierDerivative(t, x1, x2)
            if abs(d) < 1e-6 { return bisect(u, x1, x2) }
            t -= dx / d
        }
        // Newton can leave [0, 1] on extreme handles; bisection is the safe answer there.
        if t < 0 || t > 1 { return bisect(u, x1, x2) }
        return t
    }

    private static func bisect(_ u: Double, _ x1: Double, _ x2: Double) -> Double {
        var lo = 0.0
        var hi = 1.0
        var t = u
        for _ in 0..<30 {
            t = (lo + hi) / 2
            let x = bezierComponent(t, x1, x2)
            if abs(x - u) < 1e-7 { return t }
            if x < u { lo = t } else { hi = t }
        }
        return t
    }

    // MARK: - Spring

    /// The spring's step response, stretched so its settle time (to 0.1%) maps onto the segment.
    static func springStep(_ u: Double, response: Double, damping: Double) -> Double {
        let r = min(max(response, 0.05), 5)
        let z = min(max(damping, 0.05), 1)
        let omega = 2 * Double.pi / r
        let settle = -log(0.001) / (z * omega)
        let tau = u * settle
        if z < 1 {
            let wd = omega * (1 - z * z).squareRoot()
            return 1 - exp(-z * omega * tau) * (cos(wd * tau) + (z * omega / wd) * sin(wd * tau))
        }
        return 1 - exp(-omega * tau) * (1 + omega * tau)
    }
}
