// Phase 0 of the motion work (proposal §5): the shared motion tokens, `rotation3D` poses, `haptic` on
// SDUI actions, and `text.countUp`. Every key here is new and optional, so older SDKs ignore it.

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Motion tokens

/// The four motion tokens shared by 2D poses and 3D scenes; the curves are SceneEase's (scene-v1 §2).
enum SDUIMotionToken: String {
    case enter, exit, emphasis, micro

    var ease: SceneEase {
        switch self {
        case .enter: return .enter
        case .exit: return .exit
        case .emphasis: return .emphasis
        case .micro: return .micro
        }
    }

    /// The SwiftUI animation for a state change. With a `duration`, the token's §2 curve spans exactly that
    /// segment, as in a scene: a spring is its step response stretched so it settles at the segment's end
    /// (round 5 NM-2: a native spring with the duration as its response finished the payoff turn in ~0.3 s).
    /// Without one, the token's own spring or curve runs.
    @available(iOS 17.0, *)
    func animation(duration: Double?) -> Animation {
        if let duration {
            return Animation(SDUIStretchedEase(ease: ease, duration: max(duration, 0.01) * SDUIPhase0TimeScale.value))
        }
        switch self {
        case .enter: return .spring(response: 0.42, dampingFraction: 0.78)
        case .emphasis: return .spring(response: 0.55, dampingFraction: 0.62)
        case .exit: return .timingCurve(0.5, 0, 0.75, 0, duration: 0.32)
        case .micro: return .timingCurve(0, 0, 0.58, 1, duration: 0.18)
        }
    }
}

/// A scene-v1 §2 ease over a fixed segment, as a SwiftUI animation: the value at `time` is `ease(time / duration)`.
@available(iOS 17.0, *)
struct SDUIStretchedEase: CustomAnimation {
    let ease: SceneEase
    let duration: Double

    static func == (a: Self, b: Self) -> Bool { a.ease == b.ease && a.duration == b.duration }
    func hash(into hasher: inout Hasher) {
        hasher.combine(duration)
        hasher.combine(String(describing: ease))
    }

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        guard time < duration else { return nil }
        return value.scaled(by: ease.value(time / duration))
    }
}

/// Test-only slow motion for Phase 0 state animations (durations and delays), so a capture that costs more
/// than a frame still samples every frame of a turn. Always 1 outside tests.
enum SDUIPhase0TimeScale {
    #if DEBUG
    nonisolated(unsafe) static var value: Double = 1
    #else
    static let value: Double = 1
    #endif
}

// MARK: - rotation3D

@available(iOS 17.0, *)
struct SDUIRotation3DModifier: ViewModifier {
    let x: Double
    let y: Double
    let z: Double
    let perspective: CGFloat
    let backface: SDUIBackface
    let back: SDUIElement?
    @Environment(\.sduiRenderEnvironment) private var renderEnv

    /// Always applied (0° when absent), so a state that adds a turn animates it instead of swapping identity.
    init(rotation: SDUIRotation3D?) {
        x = Self.clamped(rotation?.x)
        y = Self.clamped(rotation?.y)
        z = Self.clamped(rotation?.z)
        perspective = CGFloat(min(max(rotation?.perspective ?? 1, 0), 4))
        backface = rotation?.backface ?? .hidden
        back = rotation?.back
    }

    func body(content: Content) -> some View {
        // At rest (the end angles), only the face toward the viewer is in the accessibility tree and takes hits
        // (N-i6); in flight the GeometryEffects below pick the drawn face per frame.
        let restsAway = cos(x * .pi / 180) * cos(y * .pi / 180) < -1e-6
        let frontShown = !restsAway || (back == nil && backface == .visible)
        return content
            .accessibilityHidden(!frontShown)
            .allowsHitTesting(frontShown)
            // §20.1: the face is picked per frame from the in-flight angles (a GeometryEffect is interpolated
            // with the turn; a plain ViewModifier body would only see the end value).
            .modifier(SDUIFaceEffect(x: x, y: y, role: back == nil && backface == .visible ? .always : .front))
            .overlay {
                // The effect sits on a container that is always there: a `back` authored only on the target
                // state still turns with the angles it is mounted between.
                ZStack {
                    if let back, let context = renderEnv.context {
                        SDUIElementRenderer(element: back, context: context, offer: renderEnv.offer, category: renderEnv.category, instructionStep: renderEnv.instructionStep)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            // Arrives with the state, under its animation: no fade, the face effect shows it.
                            .transition(.identity)
                    }
                }
                .modifier(SDUIFaceEffect(x: x, y: y, role: .back))
                // A back at rest toward the viewer takes taps; a button on it is reachable (round 6 P2-1).
                .allowsHitTesting(restsAway && back != nil)
                .accessibilityHidden(!(restsAway && back != nil))
            }
            .rotation3DEffect(.degrees(z), axis: (0, 0, 1), perspective: perspective)
            .rotation3DEffect(.degrees(x), axis: (1, 0, 0), perspective: perspective)
            .rotation3DEffect(.degrees(y), axis: (0, 1, 0), perspective: perspective)
    }

    static func clamped(_ degrees: Double?) -> Double {
        min(max(degrees ?? 0, -3600), 3600)
    }
}

/// Shows or collapses one face of a `rotation3D` element from the in-flight x and y angles. The plane faces
/// the viewer while cos(x)·cos(y) ≥ 0 (z spins in plane). The back is pre-mirrored on the axis that turned it
/// away, so it reads the right way round.
struct SDUIFaceEffect: GeometryEffect {
    enum Role { case front, back, always }

    var x: Double
    var y: Double
    let role: Role

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(x, y) }
        set {
            x = newValue.first
            y = newValue.second
        }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let cosX = cos(x * .pi / 180), cosY = cos(y * .pi / 180)
        let away = cosX * cosY < -1e-6
        switch role {
        case .always:
            return ProjectionTransform(.identity)
        case .front:
            return away ? Self.collapsed(size) : ProjectionTransform(.identity)
        case .back:
            guard away else { return Self.collapsed(size) }
            let sx: CGFloat = cosY < 0 ? -1 : 1, sy: CGFloat = cosX < 0 ? -1 : 1
            return ProjectionTransform(CGAffineTransform(translationX: size.width / 2, y: size.height / 2)
                .scaledBy(x: sx, y: sy)
                .translatedBy(x: -size.width / 2, y: -size.height / 2))
        }
    }

    /// Scaled to nothing about the centre (an exact 0 would be a singular transform).
    private static func collapsed(_ size: CGSize) -> ProjectionTransform {
        let k: CGFloat = 0.0001
        return ProjectionTransform(CGAffineTransform(translationX: size.width / 2, y: size.height / 2)
            .scaledBy(x: k, y: k)
            .translatedBy(x: -size.width / 2, y: -size.height / 2))
    }
}

// MARK: - haptic on actions

/// `"haptic": "medium"` or `{ "light": 0.4 }` on any SDUI action. Decoding never throws past here.
struct SDUIHaptic: Decodable, Equatable {
    let kind: String
    let intensity: Double

    static let kinds: Set<String> = ["selection", "light", "medium", "heavy", "rigid", "soft", "success", "warning", "error"]

    init(kind: String, intensity: Double = 1) {
        self.kind = kind
        self.intensity = min(max(intensity, 0), 1)
    }

    init(from decoder: Decoder) throws {
        if let s = try? decoder.singleValueContainer().decode(String.self) {
            guard Self.kinds.contains(s) else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown haptic")) }
            self.init(kind: s)
            return
        }
        let json = try SceneJSON(from: decoder)
        guard let o = json.objectValue, o.count == 1, let key = o.keys.first, Self.kinds.contains(key),
              let value = o[key]?.numberValue else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown haptic"))
        }
        self.init(kind: key, intensity: value)
    }
}

#if canImport(UIKit)
/// Prepared UIKit generators for action haptics, made once (the first of each style costs a frame).
/// No CoreHaptics here: only a scene's `texture` needs an engine (P1-10).
@MainActor
enum SDUIHapticPlayer {
    private static var impacts: [UIImpactFeedbackGenerator.FeedbackStyle: UIImpactFeedbackGenerator] = [:]
    private static let selection = UISelectionFeedbackGenerator()
    private static let notification = UINotificationFeedbackGenerator()

    /// Makes and prepares every generator up front.
    static func prepare() {
        for style in [UIImpactFeedbackGenerator.FeedbackStyle.light, .medium, .heavy, .rigid, .soft] {
            let generator = impacts[style] ?? UIImpactFeedbackGenerator(style: style)
            impacts[style] = generator
            generator.prepare()
        }
        selection.prepare()
        notification.prepare()
    }

    /// The one kind-to-generator mapping, shared by action haptics and scene haptics.
    static func play(_ haptic: SDUIHaptic) {
        switch haptic.kind {
        case "selection":
            selection.selectionChanged()
            selection.prepare()
        case "success": notification.notificationOccurred(.success)
        case "warning": notification.notificationOccurred(.warning)
        case "error": notification.notificationOccurred(.error)
        default:
            let style: UIImpactFeedbackGenerator.FeedbackStyle
            switch haptic.kind {
            case "light": style = .light
            case "heavy": style = .heavy
            case "rigid": style = .rigid
            case "soft": style = .soft
            default: style = .medium
            }
            let generator = impacts[style] ?? UIImpactFeedbackGenerator(style: style)
            impacts[style] = generator
            generator.impactOccurred(intensity: CGFloat(haptic.intensity))
            generator.prepare()
        }
    }
}
#endif

// MARK: - text.countUp

/// `countUp { duration, ease, from }`: the first number in the text rolls from `from` to its value.
struct SDUICountUp: Decodable, Equatable {
    var duration: Double?
    var ease: String?
    var from: Double?

    var resolvedDuration: Double { min(max(duration ?? 0.8, 0), 10) * SDUIPhase0TimeScale.value }

    static let minimumRoll: Double = 5

    /// The text at `progress` (0...1): only the first number changes, keeping its decimals, its digit
    /// grouping ("1,250") and the rest of the string.
    func frame(_ final: String, progress: Double) -> String {
        guard let range = final.range(of: #"\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+(?:[.,]\d+)?"#, options: .regularExpression) else { return final }
        let token = String(final[range])
        let grouped = token.range(of: #"^\d{1,3}(,\d{3})+"#, options: .regularExpression) != nil
        // A comma is a grouping separator when it groups thousands, else a decimal comma ("2,5").
        let decimalSeparator: Character = grouped ? "." : (token.contains(",") ? "," : ".")
        let normalized = grouped ? token.replacingOccurrences(of: ",", with: "") : token.replacingOccurrences(of: ",", with: ".")
        let target = Double(normalized) ?? 0
        let decimals = token.split(separator: decimalSeparator).dropFirst().first?.count ?? 0
        let curve = ease.flatMap { SDUIMotionToken(rawValue: $0)?.ease ?? SceneEase.named($0) } ?? .easeOut
        let start = from ?? 0
        // A roll over fewer than 5 reads as a different, smaller gift ("0 month free"): show it settled (M1).
        guard abs(target - start) >= Self.minimumRoll else { return final }
        // A count is a tween: it never passes its target (or its start), even on an overshooting curve, so a
        // spring never shows a false value like "31 days" on its way to 30 (match round 1, #25).
        let eased = start + (target - start) * curve.value(min(max(progress, 0), 1))
        let value = progress >= 1 ? target : min(max(eased, min(start, target)), max(start, target))
        var shown = String(format: "%.\(decimals)f", value)
        if grouped {
            let parts = shown.split(separator: ".", omittingEmptySubsequences: false)
            let whole = String(parts[0])
            var out = ""
            for (i, ch) in whole.reversed().enumerated() {
                if i > 0, i % 3 == 0 { out.append(",") }
                out.append(ch)
            }
            shown = String(out.reversed()) + (parts.count > 1 ? "." + parts[1] : "")
        } else if decimalSeparator == "," {
            shown = shown.replacingOccurrences(of: ".", with: ",")
        }
        return final.replacingCharacters(in: range, with: shown)
    }
}

/// Rolls the number up once on appear, then shows the final text.
@available(iOS 15.0, *)
struct SDUICountUpView<Label: View>: View {
    let final: String
    let spec: SDUICountUp
    @ViewBuilder let label: (String) -> Label
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start: Date?
    /// Flips when the roll ends, so the timeline stops redrawing (P2-3).
    @State private var done = false

    var body: some View {
        if reduceMotion || spec.resolvedDuration == 0 || done {
            label(final)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 60, paused: false)) { timeline in
                label(spec.frame(final, progress: progress(at: timeline.date)))
            }
            .onAppear {
                if start == nil { start = Date() }
                DispatchQueue.main.asyncAfter(deadline: .now() + spec.resolvedDuration) { done = true }
            }
            // The accessible value is always the final text, never a rolling number.
            .accessibilityLabel(final)
        }
    }

    private func progress(at date: Date) -> Double {
        guard let start else { return 0 }
        return date.timeIntervalSince(start) / spec.resolvedDuration
    }
}
