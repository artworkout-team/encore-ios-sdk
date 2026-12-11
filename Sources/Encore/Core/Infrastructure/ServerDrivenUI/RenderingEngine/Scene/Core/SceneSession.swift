// One play of a scene, summarised when it ends for `sdk_scene_session`: how it ended, how far it got, how long the
// load took and the frame clock per state. Pure, so both the host and the tests build it the same way.

import Foundation

/// One state's frame clock in a play.
struct SceneSessionFrames: Equatable, Sendable {
    let state: String
    let p95Ms: Double
    let maxMs: Double
    let over33: Int
    let pctOver16_7: Double
}

/// How a play ended (`sdk_scene_session`, amendment 1 definitions).
struct SceneSessionSummary: Equatable, Sendable {
    let sceneId: String
    let sceneLevel: Int
    let tier: String
    /// `completed`, `skipped` or `fallback`.
    let outcome: String
    /// Beside a `fallback`: the analytics reason and its stage.
    let fallbackReason: String?
    let stage: String?
    let furthestState: String
    let loadMs: Int
    let frames: [SceneSessionFrames]

    /// The most states a play reports.
    static let maxFrames = 64

    /// A play that mounted. `entered` is every state entered, in order; `held` is the analytics reason it held after
    /// a failure. Completed: it handed the sheet on (`emit setState`), or entered a state nothing can leave (no
    /// transitions of its own, and none on the machine, which can leave any state).
    static func mounted(model: SceneModel, entered: [String], metrics: [String: [String: Double]],
                        held: String?, handedOff: Bool, loadMs: Int) -> SceneSessionSummary {
        let machineCanLeave = !model.machine.on.isEmpty
        let completed = handedOff || (!machineCanLeave && entered.contains { model.machine.states[$0].map { $0.on.isEmpty } == true })
        let frames = entered.prefix(maxFrames).map { state in
            let m = metrics[state] ?? [:]
            return SceneSessionFrames(state: state, p95Ms: m["p95Ms"] ?? 0, maxMs: m["maxMs"] ?? 0,
                                      over33: Int(m["over33Ms"] ?? 0), pctOver16_7: min(max(m["pctOver16_7Ms"] ?? 0, 0), 100))
        }
        return SceneSessionSummary(
            sceneId: model.id, sceneLevel: model.level, tier: "standard",
            outcome: held != nil ? "fallback" : (completed ? "completed" : "skipped"),
            fallbackReason: held, stage: held != nil ? "mounted" : nil,
            furthestState: entered.last ?? "", loadMs: max(loadMs, 0), frames: Array(frames))
    }

    /// A play the device declined before mount: it drew `ui.fallback`, so nothing played.
    static func declined(sceneId: String, sceneLevel: Int, reason: String, loadMs: Int?) -> SceneSessionSummary {
        SceneSessionSummary(sceneId: sceneId, sceneLevel: sceneLevel, tier: tier(for: reason), outcome: "fallback",
                            fallbackReason: reason, stage: "presentation", furthestState: "", loadMs: max(loadMs ?? 0, 0), frames: [])
    }

    /// The preflight tier a declined play reports: the reason in lower camelCase.
    static func tier(for reason: String) -> String {
        let parts = reason.split(separator: "_")
        guard let first = parts.first else { return "standard" }
        return String(first) + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }
}
