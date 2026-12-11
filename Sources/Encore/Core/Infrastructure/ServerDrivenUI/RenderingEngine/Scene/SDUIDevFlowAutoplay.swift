// DEBUG only: `-SDUIDevAutoplay <inputs.json>` plays a scene flow (§14.1 inputs) live on the real clock, in a
// running app, for screen recordings. The 2D steps go through the real SDUI action of the button that makes
// them (`setState <x>`, or `reportCompletion` for payoff); the scene steps go to the live scene host.

#if DEBUG && canImport(UIKit) && canImport(SceneKit)
import UIKit

@available(iOS 17.0, *)
@MainActor
final class SDUIDevFlowAutoplay: NSObject {
    private static var running: SDUIDevFlowAutoplay?

    private let config: SDUIConfig
    private weak var context: SDUIContext?
    private var prelude: [SceneInputScript.Step]
    private let script: SceneInputScript
    private var player: SceneScriptPlayer?
    private var link: CADisplayLink?
    private var waitUntil: Date?
    private var preludeIndex = 0

    static func start(config: SDUIConfig, context: SDUIContext) {
        // A launch argument or the same key in UserDefaults (a device build registers it); a relative path is under
        // the fixture root, so a bundled script plays on a device.
        guard running == nil, let raw = SDUIDevConfig.launchArgumentValue("-SDUIDevAutoplay"),
              let path = raw.hasPrefix("/") ? raw : SDUIDevConfig.fixtureRoot?.appendingPathComponent(raw).path,
              let data = FileManager.default.contents(atPath: path),
              let json = SceneJSON.parse(data), let script = SceneInputScript.parse(json) else { return }
        let driver = SDUIDevFlowAutoplay(config: config, context: context, script: script)
        running = driver
        driver.begin()
    }

    private init(config: SDUIConfig, context: SDUIContext, script: SceneInputScript) {
        self.config = config
        self.context = context
        self.script = script
        // The steps before the scene exists (the store's hold and the tap into the pack) run on wall time here;
        // the rest runs once the scene host is live.
        var lead: [SceneInputScript.Step] = []
        for step in script.steps {
            if case .wait = step { lead.append(step); continue }
            if case .batches(let b) = step, b.allSatisfy({ $0.inputs.allSatisfy(Self.isSdui) }) { lead.append(step); break }
            break
        }
        prelude = lead
    }

    private static func isSdui(_ request: SceneInputScript.SceneInputRequest) -> Bool {
        if case .raw(.sduiState) = request { return true }
        return false
    }

    private func begin() {
        Logger.info(.presentation, "[SCENE] dev autoplay: \(script.steps.count) steps")
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc private func tick() {
        guard let context else { return stop() }
        // The hold on the first screen counts from when its scenes are up (loading can delay the sheet).
        if preludeIndex == 0, waitUntil == nil {
            let hosts = SceneHostView.devLoaded
            guard !hosts.isEmpty, hosts.allSatisfy({ $0.core.isStarted }) else { return }
        }
        if preludeIndex < prelude.count {
            if let until = waitUntil {
                guard !(Date() < until) else { return }
                waitUntil = nil
                preludeIndex += 1
                return
            }
            switch prelude[preludeIndex] {
            case .wait(let seconds):
                waitUntil = Date().addingTimeInterval(seconds)
            case .batches(let batches):
                for request in batches.flatMap(\.inputs) {
                    if case .raw(.sduiState(let name)) = request { tap(into: name, context: context) }
                }
                preludeIndex += 1
            case .untilState:
                preludeIndex += 1
            }
            return
        }
        // The scene that plays the flow: `-SDUIDevAutoplayScene <id>`, else the loaded scene with the most clips
        // (a store carousel beside it has a few).
        let args = ProcessInfo.processInfo.arguments
        let wanted = args.firstIndex(of: "-SDUIDevAutoplayScene").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        let hosts = SceneHostView.devLoaded
        let target = wanted.flatMap { id in hosts.first { $0.core.model.id == id } }
            ?? hosts.max { $0.core.model.clips.count < $1.core.model.clips.count }
        guard let host = target, host.core.isStarted else { return }
        if player == nil {
            let rest = SceneInputScript(dt: script.dt, offerCount: script.offerCount, steps: Array(script.steps.dropFirst(prelude.count)))
            let p = SceneScriptPlayer(script: rest)
            p.sendsSduiToCore = false
            p.onSdui = { [weak self, weak context] name in
                guard let self, let context else { return }
                self.tap(into: name, context: context)
            }
            player = p
        }
        // One script tick per display frame: the host steps its core on the real clock meanwhile.
        if let player, !player.prepareTick(host.core), player.isFinished { stop() }
        host.wake()
    }

    /// The real SDUI action of the button that leads to `state`; a state no button sets (the claim's return
    /// from the browser) is set directly.
    private func tap(into state: String, context: SDUIContext) {
        guard let button = Self.button(leadingTo: state, in: config.root) else {
            Logger.info(.presentation, "[SCENE] dev autoplay: no button for \(state), setting it")
            context.setState(state)
            return
        }
        Logger.info(.presentation, "[SCENE] dev autoplay: tapping into \(state)")
        SDUIElementRenderer(element: .button(button), context: context).handleAction(button.action, elementId: button.elementId?.value)
    }

    private static func button(leadingTo state: String, in element: SDUIElement) -> SDUIButton? {
        if case .button(let b) = element {
            if b.action.type == .setState, b.action.setState == state { return b }
            if b.action.type == .reportCompletion, b.action.onSuccessState == state { return b }
        }
        for child in element.children {
            if let found = button(leadingTo: state, in: child) { return found }
        }
        return nil
    }

    private func stop() {
        link?.invalidate()
        link = nil
        Self.running = nil
        Logger.info(.presentation, "[SCENE] dev autoplay: done")
    }
}
#endif
