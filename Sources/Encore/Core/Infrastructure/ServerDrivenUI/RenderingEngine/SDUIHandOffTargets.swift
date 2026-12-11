// The 2D side of a scene's handOff flight (scene-v1 §10): the elements a mounted scene's cards fly into report their
// frames here, and the scene holds each one hidden until its card lands on it. Its own object, so a per-frame opacity
// change re-renders only the target elements, never the whole tree.

import Combine
import SwiftUI

/// Not actor-isolated, as the context that owns it isn't (it's made in `SDUIContext`'s property initializers); it is
/// only ever touched on the main thread, by the views and the scene host.
final class SDUIHandOffTargets: ObservableObject {
    /// Declared, so the default getter never reflects over this class's fields.
    nonisolated(unsafe) let objectWillChange = ObservableObjectPublisher()
    /// The authored `elementId`s a mounted scene's `handOff`s name: only these report frames.
    @DirectPublished private(set) var ids: Set<String> = []
    /// Each target's last laid-out frame, in window points (read through `frame(of:)`).
    private var frames: [String: CGRect] = [:]
    /// A target's opacity while a hand-off holds or dissolves it in; absent is drawn as authored.
    @DirectPublished private(set) var opacity: [String: Double] = [:]

    func register(_ ids: Set<String>) {
        checkMain("register")
        guard !ids.isSubset(of: self.ids) else { return }
        self.ids.formUnion(ids)
    }

    func report(_ id: String, frame: CGRect) {
        checkMain("report")
        frames[id] = frame
    }

    func frame(of id: String) -> CGRect? {
        checkMain("frame(of:)")
        return frames[id]
    }

    func setOpacity(_ id: String, _ value: Double?) {
        checkMain("setOpacity")
        guard opacity[id] != value else { return }
        opacity[id] = value
    }

    #if DEBUG
    /// Our own test target sets this, so an off-main touch fails the test. Unset (any host app's Debug build) it
    /// is only a logged warning: the SDK must never trap a publisher's app.
    nonisolated(unsafe) static var offMainHandler: ((String) -> Void)?
    #endif

    /// Every touch is on the main thread (the views, and the scene host's display link); nothing else guards it.
    private func checkMain(_ what: String) {
        #if DEBUG
        guard !Thread.isMainThread else { return }
        let message = "SDUIHandOffTargets.\(what) off the main thread"
        if let handler = Self.offMainHandler { handler(message) } else { Logger.warn(.presentation, "[SCENE] \(message)") }
        #endif
    }
}

/// Reports a hand-off target's frame and draws it at the opacity the flight sets. An element without an authored id
/// is passed through untouched, so only ids observe the targets.
@available(iOS 17.0, *)
struct SDUIHandOffTargetModifier: ViewModifier {
    let id: String?
    let targets: SDUIHandOffTargets

    func body(content: Content) -> some View {
        if let id {
            SDUIHandOffTarget(content: content, id: id, targets: targets)
        } else {
            content
        }
    }
}

@available(iOS 17.0, *)
private struct SDUIHandOffTarget<Content: View>: View {
    let content: Content
    let id: String
    @ObservedObject var targets: SDUIHandOffTargets

    var body: some View {
        if targets.ids.contains(id) {
            content
                .opacity(targets.opacity[id] ?? 1)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { targets.report(id, frame: $0) }
        } else {
            content
        }
    }
}
