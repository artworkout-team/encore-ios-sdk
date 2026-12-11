// The input-script runner of scene-v1 §14.1. The parity test drives it headless; the renderer's
// autoplay uses the same script, one batch per frame, so the video and the log agree. DEBUG only: a release
// build carries no harness, only the inert stand-ins at the end of this file.

import Foundation

#if DEBUG

/// A parsed `*.inputs.json` script, expanded into per-tick input batches.
struct SceneInputScript: Sendable {
    enum Step: Sendable {
        case wait(Double)
        case untilState(String)
        /// Input batches, with the number of ticks to run after each (Q6).
        case batches([(inputs: [SceneInputRequest], ticks: Int)])
    }

    /// A harness input; selectors resolve against the core when sent.
    enum SceneInputRequest: Sendable {
        case tap(String?)
        case raw(SceneInput)
        case strokeProgress(Double, began: Bool)
        case strokeRelease
        /// §21.10: dump the named state into the log.
        case dump([String])
    }

    var dt: Double
    var offerCount: Int
    var steps: [Step]

    static func parse(_ json: SceneJSON) -> SceneInputScript? {
        guard let o = json.objectValue, let dt = o["dt"]?.numberValue, dt > 0,
              let list = o["steps"]?.arrayValue else { return nil }
        let offerCount = Int(o["offerCount"]?.numberValue ?? 3)
        var steps: [Step] = []
        for raw in list {
            guard let s = raw.objectValue, let key = s.keys.first, let value = s[key] else { return nil }
            switch key {
            case "wait":
                guard let w = value.numberValue else { return nil }
                steps.append(.wait(w))
            case "untilState":
                guard let name = value.stringValue else { return nil }
                steps.append(.untilState(name))
            case "tap":
                steps.append(.batches([([.tap(value.stringValue)], 0)]))
            case "sdui":
                guard let name = value.stringValue else { return nil }
                steps.append(.batches([([.raw(.sduiState(name))], 0)]))
            case "drag":
                guard let d = value.objectValue, let points = d["points"]?.arrayValue?.compactMap(\.numberValue),
                      let durations = d["durations"]?.arrayValue?.compactMap(\.numberValue),
                      points.count >= 2, durations.count == points.count - 1 else { return nil }
                let release = d["release"].flatMap { if case .bool(let b) = $0 { return b }; return nil } ?? true
                var batches: [(inputs: [SceneInputRequest], ticks: Int)] = [([.raw(.dragBegan), .raw(.dragMoved(dx: points[0], dy: 0))], 1)]
                for k in 1..<points.count {
                    let n = max(1, Int((durations[k - 1] / dt).rounded()))
                    for j in 1...n {
                        let x = points[k - 1] + (points[k] - points[k - 1]) * Double(j) / Double(n)
                        batches.append(([.raw(.dragMoved(dx: x, dy: 0))], 1))
                    }
                }
                let lastDuration = max(durations[durations.count - 1], 1e-6)
                let velocity = (points[points.count - 1] - points[points.count - 2]) / lastDuration
                if release, var last = batches.popLast() {
                    last.inputs.append(.raw(.dragEnded(vx: velocity, vy: 0)))
                    last.ticks = 0
                    batches.append(last)
                } else if var last = batches.popLast() {
                    last.ticks = 0
                    batches.append(last)
                }
                steps.append(.batches(batches))
            case "press":
                guard let p = value.stringValue, p == "down" || p == "up" else { return nil }
                steps.append(.batches([([.raw(p == "down" ? .pressBegan : .pressEnded)], 0)]))
            case "tilt":
                guard let t = value.arrayValue?.compactMap(\.numberValue), t.count == 2 else { return nil }
                steps.append(.batches([([.raw(.tilt(xDegrees: t[0], yDegrees: t[1]))], 0)]))
            case "dump":
                guard let keys = value.arrayValue?.compactMap(\.stringValue) else { return nil }
                steps.append(.batches([([.dump(keys)], 0)]))
            case "stroke":
                guard let st = value.objectValue, let progress = st["progress"]?.arrayValue?.compactMap(\.numberValue),
                      !progress.isEmpty, let interval = st["interval"]?.numberValue else { return nil }
                let n = max(1, Int((interval / dt).rounded()))
                var batches: [(inputs: [SceneInputRequest], ticks: Int)] = []
                for (i, p) in progress.enumerated() {
                    var inputs: [SceneInputRequest] = [.strokeProgress(p, began: i == 0)]
                    let last = i == progress.count - 1
                    if last { inputs.append(.strokeRelease) }
                    batches.append((inputs, last ? 0 : n))
                }
                steps.append(.batches(batches))
            default:
                return nil
            }
        }
        return SceneInputScript(dt: dt, offerCount: offerCount, steps: steps)
    }
}

/// Plays a script one tick at a time, so the headless harness and a live autoplay share one reading of §14.1.
final class SceneScriptPlayer {
    let script: SceneInputScript
    private(set) var failure: String?
    private var index = 0
    private var remaining: Int?
    private var baseline: Int?
    private var waited = 0
    private var batch = 0
    private var batchTicks: Int?

    /// Told about each `sdui` step, so a harness that mounts the 2D layer moves its state too.
    var onSdui: ((String) -> Void)?
    /// False when `onSdui` moves a real 2D layer whose host already forwards its state to the core.
    var sendsSduiToCore = true

    init(script: SceneInputScript) {
        self.script = script
    }

    var isFinished: Bool { index >= script.steps.count || failure != nil }

    /// Sends this tick's inputs; returns true when the caller should now step the core by `script.dt`.
    func prepareTick(_ core: SceneCore) -> Bool {
        while index < script.steps.count, failure == nil {
            switch script.steps[index] {
            case .wait(let s):
                let left = remaining ?? Int((s / script.dt).rounded())
                if left > 0 {
                    remaining = left - 1
                    return true
                }
                next()
            case .untilState(let name):
                let count = Self.entryCount(core, name)
                let base = baseline ?? count
                baseline = base
                if count > base {
                    next()
                } else if waited >= Int((30 / script.dt).rounded()) {
                    failure = "untilState \(name) timed out"
                    return false
                } else {
                    waited += 1
                    return true
                }
            case .batches(let batches):
                guard batch < batches.count else {
                    next()
                    continue
                }
                if batchTicks == nil {
                    for request in batches[batch].inputs {
                        if case .raw(.sduiState(let name)) = request {
                            onSdui?(name)
                            if !sendsSduiToCore { continue }
                        }
                        Self.send(request, to: core)
                    }
                    batchTicks = batches[batch].ticks
                }
                if let left = batchTicks, left > 0 {
                    batchTicks = left - 1
                    return true
                }
                batch += 1
                batchTicks = nil
            }
        }
        return false
    }

    private func next() {
        index += 1
        remaining = nil
        baseline = nil
        waited = 0
        batch = 0
        batchTicks = nil
    }

    static func entryCount(_ core: SceneCore, _ name: String) -> Int {
        core.log.entries.filter { $0.kind == "state" && $0.detail == name }.count
    }

    static func send(_ request: SceneInputScript.SceneInputRequest, to core: SceneCore) {
        switch request {
        case .tap(let selector):
            core.send(.tap(hit: selector.flatMap { core.resolve($0).first }))
        case .raw(let input):
            core.send(input)
        case let .strokeProgress(p, began):
            guard let state = core.model.machine.states[core.currentState] else { return }
            for case let .input(.stroke(_, from, to, _, _, _)) in state.whileItems {
                let u = from.0 + (to.0 - from.0) * p
                let v = from.1 + (to.1 - from.1) * p
                core.send(began ? .strokeBegan(u: u, v: v) : .strokeMoved(u: u, v: v))
                return
            }
        case .strokeRelease:
            core.send(.strokeEnded)
        case .dump(let keys):
            core.dump(keys)
        }
    }
}

/// Runs a whole script headless with fixed dt. `onTick` lets a renderer capture frames.
final class SceneHarness {
    let core: SceneCore
    let player: SceneScriptPlayer

    init(core: SceneCore, script: SceneInputScript) {
        self.core = core
        self.player = SceneScriptPlayer(script: script)
    }

    var failures: [String] { player.failure.map { [$0] } ?? [] }

    /// Runs every step; returns false if an `untilState` timed out.
    @discardableResult
    func run(onTick: ((SceneCore) -> Void)? = nil) -> Bool {
        core.start()
        while player.prepareTick(core) {
            core.step(player.script.dt)
            onTick?(core)
        }
        return player.failure == nil
    }
}
#else
/// Release builds carry no input scripts: the host's autoplay slot is always empty.
struct SceneInputScript: Sendable {}

final class SceneScriptPlayer {
    let isFinished = true
    init(script: SceneInputScript) {}
}
#endif
