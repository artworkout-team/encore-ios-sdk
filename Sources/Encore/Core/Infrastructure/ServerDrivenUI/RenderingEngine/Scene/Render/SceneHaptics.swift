// The scene's haptic vocabulary (proposal §4.6) on iOS. Generators are made once and kept prepared
// (the first of each style costs a frame), and CoreHaptics runs on its own queue, never on main.

#if canImport(UIKit)
import CoreHaptics
import UIKit

@MainActor
final class SceneHaptics {
    private let texture = SceneHapticTexture()

    /// Prepares the shared action-haptic generators, and starts the CoreHaptics engine off main.
    func prepare() {
        SDUIHapticPlayer.prepare()
        texture.prepare()
    }

    /// Plays one beat now, or after `delay`. One mapping for 2D and scene haptics (round 6 P2-9).
    func play(kind: String, intensity: Double, delay: Double) {
        let haptic = SDUIHaptic(kind: kind, intensity: intensity)
        guard delay > 0.001 else { return SDUIHapticPlayer.play(haptic) }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { SDUIHapticPlayer.play(haptic) }
    }

    func textureStart(sharpness: Double) { texture.begin(sharpness: Float(sharpness)) }
    func textureUpdate(intensity: Double) { texture.update(intensity: Float(intensity)) }
    func textureStop() { texture.end() }

    /// Stops the CoreHaptics engine (it never auto-shuts down) when the scene goes away.
    func shutdown() { texture.shutdown() }

    /// Off a window the texture engine is not restarted when the system stops it (P1-5).
    func setActive(_ active: Bool) { texture.setActive(active) }
}

/// One continuous CoreHaptics event with a dynamic intensity (the `texture` haptic). Silent without hardware.
final class SceneHapticTexture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "encore.scene.haptics")
    private var engine: CHHapticEngine?
    private var player: CHHapticAdvancedPatternPlayer?
    private var playing = false
    private var sharpness: Float = 0.5
    private var active = true

    func setActive(_ value: Bool) {
        queue.async { [self] in
            active = value
            // Off window the engine stops, so a parked or fallen-back host costs nothing; it restarts on return.
            if value { try? engine?.start() } else { engine?.stop(completionHandler: nil) }
        }
    }

    func prepare() {
        queue.async { [self] in
            guard engine == nil, CHHapticEngine.capabilitiesForHardware().supportsHaptics,
                  let made = try? CHHapticEngine() else { return }
            made.isAutoShutdownEnabled = false
            // After the app is backgrounded the engine stops; restart it so the texture is not silent.
            made.stoppedHandler = { [weak self] _ in
                self?.queue.async {
                    guard self?.active == true else { return }
                    try? self?.engine?.start()
                }
            }
            made.resetHandler = { [weak self] in
                self?.queue.async {
                    try? self?.engine?.start()
                    self?.makePlayer()
                }
            }
            try? made.start()
            engine = made
            makePlayer()
        }
    }

    /// Replaces the player. One player per texture: a playing one is stopped first, or a second `begin` with
    /// a new sharpness would orphan a 30 s player (round 4 P2-3).
    private func makePlayer() {
        if playing {
            try? player?.stop(atTime: CHHapticTimeImmediate)
            playing = false
        }
        guard let engine else { return }
        let event = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                         CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)],
            relativeTime: 0, duration: 30)
        guard let pattern = try? CHHapticPattern(events: [event], parameters: []) else { return }
        player = try? engine.makeAdvancedPlayer(with: pattern)
    }

    func begin(sharpness: Float) {
        queue.async { [self] in
            if self.sharpness != sharpness {
                self.sharpness = sharpness
                makePlayer()
            }
            guard let player, !playing else { return }
            playing = true
            send(0)
            try? player.start(atTime: CHHapticTimeImmediate)
        }
    }

    func update(intensity: Float) {
        queue.async { [self] in if playing { send(intensity) } }
    }

    private func send(_ value: Float) {
        let p = CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: min(max(value, 0), 1), relativeTime: 0)
        try? player?.sendParameters([p], atTime: CHHapticTimeImmediate)
    }

    func shutdown() {
        queue.async { [self] in
            playing = false
            try? player?.stop(atTime: CHHapticTimeImmediate)
            player = nil
            engine?.stoppedHandler = { _ in }
            engine?.stop()
            engine = nil
        }
    }

    func end() {
        queue.async { [self] in
            guard playing else { return }
            playing = false
            try? player?.stop(atTime: CHHapticTimeImmediate)
            makePlayer()
        }
    }
}
#endif
