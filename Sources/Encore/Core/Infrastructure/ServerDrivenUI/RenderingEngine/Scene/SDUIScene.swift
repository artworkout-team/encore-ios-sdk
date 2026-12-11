// The `scene` SDUI element (scene-v1): its payload decode, the SwiftUI view that plays it, and the gate that decides
// before mount whether it can. The decode never throws: an invalid scene draws the variant's `ui.fallback` instead.

import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Metal)
import Metal
#endif

/// The decoded `scene` payload. `model` is a failure for any invalid scene, and the presentation then draws the
/// variant's `ui.fallback` instead (amendment 1): a scene carries no 2D stand-in of its own.
struct SDUIScene: Decodable {
    let persistKey: String?
    /// Where this element sits in the variant (its decode path). A persisted session belongs to one slot (§26), so
    /// two elements naming the same `persistKey` never share a live host.
    let slot: String
    var style: SDUIStyle?
    let model: Result<SceneModel, SceneParseError>
    /// The `asset:` font ids its card-face `element` textures name (amendment 5).
    var faceFontIds: Set<String> = []

    private enum CodingKeys: String, CodingKey { case persistKey, style }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        slot = decoder.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: "/")
        persistKey = try? container.decodeIfPresent(String.self, forKey: .persistKey)
        style = try? container.decodeIfPresent(SDUIStyle.self, forKey: .style)
        if let raw = try? SceneJSON(from: decoder) {
            faceFontIds = SDUIAssetFonts.faceFontIds(inScene: raw)
            // `fixture://` textures only with a dev fixture root (DEBUG harness, §19.4); nil in release builds.
            // Decoding fetches nothing: a /config decode or a stored-template restore must not download art for a
            // sheet the user may never open. The art starts loading when a sheet begins (`SceneGate.prefetchArt`).
            model = SceneParser.parse(raw, allowFixtureURLs: SDUIDevConfig.fixtureRoot != nil)
        } else {
            model = .failure(SceneParseError(reason: "decode", path: "scene"))
        }
    }

    #if canImport(UIKit) && canImport(SceneKit)
    /// Where a url texture is fetched from, for the prefetch and the pre-mount art check alike. DEBUG resolves only
    /// a dev fixture root's local files, so test runs decode variants with no network.
    static let textureURL: @Sendable (String) -> URL? = {
        #if DEBUG
        SDUIDevConfig.fixtureRoot != nil ? SDUIDevConfig.fixtureURL($0) : nil
        #else
        $0.hasPrefix("https://") ? URL(string: $0) : nil
        #endif
    }
    #endif

    /// The SDUI value the scene publishes its state under (§10).
    static func stateKey(_ id: String) -> String { "scene.\(id).state" }

    /// Keys a scene's emitted setValue may not write: the selected offer and its derived values (a scene may not
    /// select an offer, §10) and any scene's own state.
    static func isReservedValueKey(_ key: String, selectionKeys: Set<String> = []) -> Bool {
        key.hasPrefix("selected") || key.hasPrefix("scene.") || selectionKeys.contains(key)
    }
}

/// Why a valid scene can't play on this device (§13), or nil to play it.
enum ScenePreflight {
    /// The analytics reason (`scene_fallback_reason`, amendment 1) for an engine or preflight reason.
    static func fallbackReason(_ reason: String) -> String {
        switch reason {
        case "reduceMotion": return "reduced_motion"
        case "renderer", "budget": return "device_tier"
        case "lowPower": return "low_power"
        case "thermal": return "thermal"
        case "memory": return "low_ram"
        case "assets": return "assets_failed"
        case "loadTimeout": return "load_timeout"
        case "parse", "level", "unknownKey", "decode", "range": return "parse_failed"
        default: return "render_error"
        }
    }

    /// Keyed on the model's source fingerprint (round 4 P2-5): an id, offer count and node count can match two
    /// scenes with different instances or budgets. A short list; fingerprints are compared only when ids match.
    @MainActor private static var budgetMemo: [(model: SceneModel, offerCount: Int, over: Bool)] = []
    @MainActor private static var hasMetal: Bool?

    @MainActor
    static func failure(model: SceneModel, offerCount: Int) -> String? {
        // Over the node budget the scene is refused, so every engine draws the same thing. Memoised:
        // a body can evaluate many times before the scene appears.
        let memo = budgetMemo.first { $0.offerCount == offerCount && $0.model.id == model.id && $0.model.fingerprint == model.fingerprint }
        let over = memo?.over ?? {
            let value = SceneCore(model: model, offerCount: offerCount).instances.count > model.budget.nodes
            if budgetMemo.count >= 32 { budgetMemo.removeFirst() }
            budgetMemo.append((model, offerCount, value))
            return value
        }()
        if over { return "budget" }
        // Total memory, not available memory: it is stable, so both platforms decide alike (amendment 1).
        if ProcessInfo.processInfo.physicalMemory < UInt64(model.budget.minDeviceRamMB) << 20 { return "memory" }
        return failure(offerCount: offerCount)
    }

    /// Too little memory never changes on a device, unlike power, heat and motion settings. Safe off main (decode).
    static func neverPlays(_ model: SceneModel) -> Bool {
        ProcessInfo.processInfo.physicalMemory < UInt64(model.budget.minDeviceRamMB) << 20
    }

    /// The device checks a scene needs before any offer is known: memory, motion, GPU, power and heat.
    @MainActor
    static func device(model: SceneModel) -> String? {
        if ProcessInfo.processInfo.physicalMemory < UInt64(model.budget.minDeviceRamMB) << 20 { return "memory" }
        return failure(offerCount: 1)
    }

    /// A Metal device to draw with; checked once.
    @MainActor static var hasRenderer: Bool {
        #if canImport(Metal)
        let metal = hasMetal ?? (MTLCreateSystemDefaultDevice() != nil)
        hasMetal = metal
        return metal
        #else
        return false
        #endif
    }

    @MainActor
    static func failure(offerCount: Int) -> String? {
        #if canImport(UIKit)
        if UIAccessibility.isReduceMotionEnabled { return "reduceMotion" }
        #endif
        if !hasRenderer { return "renderer" }
        if offerCount == 0 { return "noOffers" }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return "lowPower" }
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical: return "thermal"
        default: return nil
        }
    }
}

#if canImport(UIKit) && canImport(SceneKit)
import SceneKit

/// Keeps a scene alive across `setState` when it names a `persistKey` (the motion stack's rule), within
/// one sheet presentation only: a new presentation tears down the previous one's hosts.
@MainActor
enum ScenePersistence {
    private static var hosts: [(key: String, presentation: String, host: SceneHostView)] = []
    static let capacity = 2

    /// The registry key: one session per presentation, persistKey and slot (§26).
    private static func key(_ presentation: String, _ persistKey: String, _ slot: String) -> String {
        "\(presentation)|\(persistKey)|\(slot)"
    }

    static func host(for persistKey: String?, slot: String, presentation: String?, make: () -> SceneHostView) -> SceneHostView {
        // No presentation id means no sheet to scope to: never share a host across sheets.
        guard let persistKey, let presentation else { return make() }
        for stale in hosts where stale.presentation != presentation { stale.host.teardown() }
        hosts.removeAll { $0.presentation != presentation || $0.host.isTornDown }
        let key = key(presentation, persistKey, slot)
        if let index = hosts.firstIndex(where: { $0.key == key }) {
            let entry = hosts.remove(at: index)
            hosts.append(entry)
            return entry.host
        }
        let made = make()
        // Only a host that is off window may be evicted: a mounted one would leave a black hole (P2-2).
        if hosts.count >= capacity {
            if let index = hosts.firstIndex(where: { $0.host.window == nil }) {
                hosts.remove(at: index).host.teardown()
            } else {
                // Every persisted host is on screen; they all go at `endPresentation` (round 4 P2-6).
                Logger.info(.presentation, "[SCENE] \(hosts.count + 1) persisted hosts, over capacity \(capacity): all on window")
            }
        }
        hosts.append((key, presentation, made))
        return made
    }

    /// A persisted host that has started: it already passed preflight, and a live scene never swaps for its
    /// fallback after that, even if Low Power Mode or Reduce Motion turns on (§13, round 4 P2-4).
    static func isLive(for persistKey: String?, slot: String, presentation: String?) -> Bool {
        guard let persistKey, let presentation else { return false }
        guard let host = hosts.first(where: { $0.key == key(presentation, persistKey, slot) })?.host else { return false }
        return host.core.isStarted && !host.isTornDown
    }

    /// Whether a persisted entry still owns `host` (so a SwiftUI dismantle must not tear it down).
    static func owns(_ host: SceneHostView) -> Bool {
        hosts.contains { $0.host === host }
    }

    /// The sheet closed: tear down every host it persisted (P1-5). The decoded art stays for the next sheet this
    /// session, trimmed to the idle cap; a memory warning empties it.
    static func endPresentation(_ presentation: String?) {
        guard let presentation else { return }
        for entry in hosts where entry.presentation == presentation { entry.host.teardown() }
        hosts.removeAll { $0.presentation == presentation }
        SceneAssetCache.shared.trim(to: SceneAssetCache.shared.idleByteCap)
        SDUIImageLoader.clearPrimed()
    }
}

/// Wraps the host view for SwiftUI, feeding SDUI state changes in as `sdui:<state>`.
struct SceneHostRepresentable: UIViewRepresentable {
    let make: () -> SceneHostView
    /// Re-points the host's callbacks at the current view, so a reused persisted host never writes a dead `@State` (P2-16).
    let configure: (SceneHostView) -> Void
    let sduiState: String

    func makeUIView(context: Context) -> SceneHostView {
        let host = make()
        configure(host)
        host.beginLoad()
        return host
    }

    func updateUIView(_ host: SceneHostView, context: Context) {
        configure(host)
        host.observeSduiState(sduiState)
        // A persisted host handed over from another representable may have been paused off window (P2-3).
        host.wake()
    }

    /// A host nobody persists is torn down with its view: clock, motion, haptics and particles all stop.
    static func dismantleUIView(_ host: SceneHostView, coordinator: ()) {
        if !ScenePersistence.owns(host) { host.teardown() }
    }
}
#endif

/// Plays a scene. The presentation decided before mount that it can play (amendment 1); a scene that still can't
/// draws nothing here, and one that fails after mount holds its last frame, never swapping to anything else.
struct SDUISceneView: View {
    let scene: SDUIScene
    @ObservedObject var context: SDUIContext

    @State private var checked = false

    var body: some View {
        Group {
            switch scene.model {
            case .failure(let error):
                // Still counts as a scene for the way out: a full-screen cover never loses its close.
                Color.clear
                    .onAppear { Logger.warn(.presentation, "[SCENE] not drawn: \(error.reason) at \(error.path)"); context.sceneDidMount() }
                    .onDisappear { context.sceneDidUnmount() }
            case .success(let model):
                if !checked, !persistedLive(model),
                   let reason = Self.drawTimeRefusal(ScenePreflight.hasRenderer ? nil : "renderer") {
                    Color.clear
                        .onAppear { Logger.warn(.presentation, "[SCENE] not drawn: \(reason)"); context.sceneDidMount() }
                        .onDisappear { context.sceneDidUnmount() }
                } else {
                    live(model)
                        .onAppear { checked = true; context.sceneDidMount() }
                        .onDisappear { context.sceneDidUnmount() }
                }
            }
        }
    }

    /// The presentation already decided this scene plays; the view refuses only what can't draw at all (no GPU).
    /// Power, heat and motion settings can change between that decision and the draw, and must not undo it.
    static func drawTimeRefusal(_ reason: String?) -> String? {
        reason == "renderer" ? reason : nil
    }

    private func persistedLive(_ model: SceneModel) -> Bool {
        #if canImport(UIKit) && canImport(SceneKit)
        return ScenePersistence.isLive(for: model.persistKey, slot: scene.slot, presentation: context.presentationId)
        #else
        return false
        #endif
    }

    @ViewBuilder
    private func live(_ model: SceneModel) -> some View {
        #if canImport(UIKit) && canImport(SceneKit)
        SceneHostRepresentable(make: { makeHost(model) }, configure: { configure($0, model: model) }, sduiState: context.currentState)
        #else
        Color.clear
        #endif
    }

    #if canImport(UIKit) && canImport(SceneKit)
    @MainActor
    private func makeHost(_ model: SceneModel) -> SceneHostView {
        ScenePersistence.host(for: model.persistKey, slot: scene.slot, presentation: context.presentationId) {
            // The offers as served when the scene is built: impressions report from this snapshot, so a
            // later `promoteOffer` can't credit the wrong offer (P1-9).
            let shown = Array(context.offers.prefix(model.offerLimit))
            let art = shown.map { offer in
                SceneOfferArt(advertiserName: offer.advertiserName, perk: offer.perk ?? "",
                              logoURL: offer.displayLogoUrl, dominantHex: nil)
            }
            let host = SceneHostView(model: model, offers: art, autoplay: SceneDevAutoplay.script)
            #if DEBUG
            if SDUIDevConfig.fixtureRoot != nil {
                host.renderer.resolveTextureURL = SDUIDevConfig.fixtureURL
                host.renderer.resolveLogoURL = SDUIDevConfig.fixtureURL
            }
            #endif
            host.shownOffers = shown
            host.renderer.elementOffers = shown
            host.renderer.elementOfferContext = context.offerContext
            host.renderer.assetFonts = context.assetFonts
            host.renderer.fontPresentation = context.presentationId
            host.lastSeenState = context.currentState
            host.loadingTint = UIColor(context.appearance.accent)
            return host
        }
    }

    /// The host's callbacks, against this view's context and state. Weak: a persisted host must not keep
    /// a closed sheet's context alive.
    @MainActor
    private func configure(_ host: SceneHostView, model: SceneModel) {
        let shown = host.shownOffers
        host.renderer.onState = { [weak context] name in
            // Written directly, not through setValue: a scene's state is not a user choice to track.
            context?.values[SDUIScene.stateKey(model.id)] = name
        }
        // A scene's emit: routed as the machine's, never as a user tap (no tap analytics, no default haptic).
        host.renderer.onEmit = { [weak context, weak host] payload in
            guard let context else { return }
            guard let data = payload.encoded(), let action = try? JSONDecoder().decode(SDUIAction.self, from: data) else {
                Logger.warn(.presentation, "[SCENE] emit dropped: not an SDUI action")
                return
            }
            if case .setState = action.type { host?.handedOff = true }
            if #available(iOS 17.0, *) { SDUIElementRenderer.handleSceneEmit(action, in: context) }
        }
        // After mount nothing swaps: the core holds its last frame, claim and dismiss keep working, and the
        // presentation reports it once (`stage: mounted`).
        host.onFallback = { [weak context] reason in context?.onSceneHeld?(ScenePreflight.fallbackReason(reason), model) }
        // §10 handOff: the elements this scene's cards fly into report their frames; the flight holds and shows them.
        let targets = context.handOffTargets
        targets.register(model.handOffElementIds)
        host.handOffFlight.frameOf = { [weak targets, weak host] id in
            guard let host, let frame = targets?.frame(of: id), host.window != nil else { return nil }
            return host.scnView.convert(frame, from: nil)
        }
        host.handOffFlight.setTargetOpacity = { [weak targets] id, value in targets?.setOpacity(id, value) }
        #if DEBUG
        // With `SceneFramesOut`, each card's landing residual goes to Documents/handoff-<scene>.json for device checks.
        host.handOffFlight.onArrive = { key, projected, target in
            SceneHandOffFlight.recordArrival(scene: model.id, key: key, projected: projected, target: target)
        }
        #endif
        host.onExitSwipe = { [weak context] in context?.sceneExitSwipe() }
        host.onSessionEnd = { [weak context] summary in context?.onSceneSessionEnd?(summary) }
        // One impression per offer per sheet: the sheet's ledger also dedupes the pager's (D17).
        host.onImpression = { [weak context] rank in
            guard let context, shown.indices.contains(rank) else { return }
            let offer = shown[rank]
            context.onOfferVisible?(offer, context.offers.firstIndex { $0.id == offer.id } ?? rank, .scene)
        }
    }
    #endif
}

/// DEBUG only: `-SceneAutoplay <inputs.json>` drives the live scene with a harness script.
enum SceneDevAutoplay {
    static var script: SceneInputScript? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-SceneAutoplay"), i + 1 < args.count,
              let data = FileManager.default.contents(atPath: args[i + 1]),
              let json = SceneJSON.parse(data) else { return nil }
        return SceneInputScript.parse(json)
        #else
        return nil
        #endif
    }
}

#if canImport(UIKit) && canImport(SceneKit)
/// Whether a variant's scenes can play, decided once before the sheet mounts (amendment 1, C8). A failure means the
/// presentation draws the variant's `ui.fallback`; a scene never swaps once mounted.
enum SceneGate {
    /// Why the variant's 3D can't play, as its analytics reason, with the scene it concerns.
    struct Verdict: Equatable {
        let reason: String
        let sceneId: String?
        let sceneLevel: Int?
        var loadMs: Int? = nil
    }

    /// The scenes in `root`, every branch included.
    static func scenes(in root: SDUIElement) -> [SDUIScene] {
        var found: [SDUIScene] = []
        func walk(_ element: SDUIElement) {
            if case .scene(let scene) = element { found.append(scene) }
            element.children.forEach(walk)
        }
        walk(root)
        return found
    }

    /// The parsed scenes in `root` at a level this engine draws that `plays` lets through on this device: the one filter
    /// the art prefetch and the prewarm share, so a new gate lands in one place.
    static func playable(in root: SDUIElement, plays: (SceneModel) -> Bool) -> [SceneModel] {
        scenes(in: root).compactMap { scene in
            guard case .success(let model) = scene.model, model.level <= SceneParser.engineLevel, plays(model) else { return nil }
            return model
        }
    }

    /// The checks that need no offers and no network (level, parse, device), so the offers fetch can already ask
    /// for the fallback's variant. Nil when every scene can play, or the variant has none.
    @MainActor
    static func preflight(_ root: SDUIElement) -> Verdict? {
        for scene in scenes(in: root) {
            switch scene.model {
            case .failure(let error):
                return Verdict(reason: ScenePreflight.fallbackReason(error.reason), sceneId: nil, sceneLevel: nil)
            case .success(let model):
                if let reason = ScenePreflight.device(model: model) {
                    return Verdict(reason: ScenePreflight.fallbackReason(reason), sceneId: model.id, sceneLevel: model.level)
                }
            }
        }
        return nil
    }

    /// The checks that need the offers (the node budget at this offer count) and the art, before mount. The art is the
    /// scenes' url textures and mesh files, awaited through the prefetch's own caches for at most `deadline` seconds. The variant's
    /// `fonts` settle beside it within the same deadline; a font never decides a verdict.
    @MainActor
    static func beforeMount(_ root: SDUIElement, offerCount: Int, deadline: TimeInterval = 3.0,
                            fonts: SDUIAssetFonts = .empty, presentation: String? = nil) async -> Verdict? {
        let fontsSettled: Task<Void, Never>? = fonts.usable.isEmpty && fonts.misses.isEmpty ? nil : Task.detached {
            _ = await SDUIAssetFontLoader.shared.settle(fonts, presentation: presentation, deadline: deadline)
        }
        guard let verdict = await artBeforeMount(root, offerCount: offerCount, deadline: deadline) else {
            await fontsSettled?.value
            return nil
        }
        return verdict
    }

    @MainActor
    private static func artBeforeMount(_ root: SDUIElement, offerCount: Int, deadline: TimeInterval) async -> Verdict? {
        let models: [SceneModel] = scenes(in: root).compactMap { try? $0.model.get() }
        for model in models where ScenePreflight.failure(model: model, offerCount: min(offerCount, model.offerLimit)) == "budget" {
            return Verdict(reason: ScenePreflight.fallbackReason("budget"), sceneId: model.id, sceneLevel: model.level)
        }
        let began = Date()
        for model in models {
            if let reason = await art(model, deadline: deadline - Date().timeIntervalSince(began)) {
                return Verdict(reason: ScenePreflight.fallbackReason(reason), sceneId: model.id, sceneLevel: model.level,
                               loadMs: Int(Date().timeIntervalSince(began) * 1000))
            }
        }
        return nil
    }

    /// `assets` when a mesh file is missing or does not match its descriptor, `loadTimeout` past the deadline. A url this
    /// build doesn't fetch is skipped, as for textures: the renderer refuses it at load.
    static func meshes(_ meshes: [String: SceneMeshAsset], resolve: @escaping @Sendable (String) -> URL?,
                       deadline: TimeInterval) async -> String? {
        let loads = meshes.values.compactMap { asset in resolve(asset.url).map { ($0, asset) } }
        guard !loads.isEmpty else { return nil }
        guard deadline > 0 else { return "loadTimeout" }
        return await race(deadline: deadline) {
            // All start at once, so one slow file doesn't hold the others back inside the deadline.
            let started = loads.map { url, asset in Task { await SceneMeshCache.shared.parts(url, asset: asset) } }
            for load in started {
                if case .failure = await load.value { return "assets" }
            }
            return nil
        }
    }

    /// `assets` when a texture or mesh fails or the decoded set is over the scene's texture budget, `loadTimeout` past the
    /// deadline.
    static func art(_ model: SceneModel, deadline: TimeInterval,
                    resolve: @escaping @Sendable (String) -> URL? = SDUIScene.textureURL) async -> String? {
        let began = Date()
        if let reason = await meshes(model.meshes, resolve: resolve, deadline: deadline) { return reason }
        let deadline = deadline - Date().timeIntervalSince(began)
        let loads: [(url: URL, limit: Int, linear: Bool, cube: Double?)] = model.textures.compactMap { id, texture in
            guard let raw = texture.url, let url = resolve(raw) else { return nil }
            return (url, texture.bytes ?? 0, texture.colorSpace == "linear", model.environment.texture == id ? model.environment.scale : nil)
        }
        guard !loads.isEmpty else { return nil }
        guard deadline > 0 else { return "loadTimeout" }
        let cap = model.budget.textureMB << 20
        let verdict = await race(deadline: deadline) {
            var total = 0
            for load in loads {
                guard let asset = await SceneKitRenderer.decodedAsset(load.url, limit: load.limit, linear: load.linear,
                                                                      environmentScale: load.cube) else { return "assets" }
                total += asset.bytes
            }
            return total > cap ? "assets" : nil
        }
        // Past the deadline the sheet draws the default: the downloads still running are cancelled, not left to finish.
        if verdict == "loadTimeout" { SceneAssetCache.shared.removeAll() }
        return verdict
    }

    /// `load`'s answer, or `loadTimeout` at `deadline`, whichever is first. Not a task group: a group waits for every
    /// child, and a download ignores cancellation, so the deadline would not bound the wait. A late answer is dropped.
    static func race(deadline: TimeInterval, _ load: @escaping @Sendable () async -> String?) async -> String? {
        let decided = Atomic(false)
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let work = Task {
                let result = await load()
                if decided.mutate({ (won: inout Bool) -> Bool in defer { won = true }; return !won }) {
                    continuation.resume(returning: result)
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(deadline, 0) * 1_000_000_000))
                if decided.mutate({ (won: inout Bool) -> Bool in defer { won = true }; return !won }) {
                    work.cancel()
                    continuation.resume(returning: "loadTimeout")
                }
            }
        }
    }
}
#endif

#if canImport(UIKit) && canImport(SceneKit)
extension SceneGate {
    /// The checks before the offers fetch, applied to a presentation's layout: a 3D variant that can't play here draws
    /// its served default from the start. The verdict, when it swapped.
    @MainActor
    static func applyPreflight(to layout: inout PresentationLayout) -> Verdict? {
        guard layout.sceneFallback == nil, let root = layout.config?.root, let verdict = preflight(root) else { return nil }
        layout.renderSceneFallback(reason: verdict.reason)
        layout.sceneFallbackSceneId = verdict.sceneId
        layout.sceneFallbackSceneLevel = verdict.sceneLevel
        layout.sceneFallbackLoadMs = verdict.loadMs
        return verdict
    }

    /// Starts the art of every scene the sheet will draw loading, as the sheet begins (after the preflight, so a phone
    /// that falls back fetches none): beside the offers fetch, so it is ready by mount. Not on a phone with too little
    /// memory to ever play a scene, and not for a level this engine can't draw.
    static func prefetchArt(_ root: SDUIElement) {
        for model in playable(in: root, plays: { !ScenePreflight.neverPlays($0) }) {
            SceneKitRenderer.prefetch(model, resolve: SDUIScene.textureURL)
            SceneKitRenderer.prefetchMeshes(model, resolve: SDUIScene.textureURL)
        }
    }

    /// Prefetches the art and compiles the programs of the scenes `root` draws, ahead of their mount. A root with no
    /// scene (a 2D variant, or a 3D one already swapped for its default) starts nothing: no download, no warm-up.
    @MainActor
    static func warm(_ root: SDUIElement) {
        guard root.containsScene else { return }
        prefetchArt(root)
        ScenePrewarm.start(root)
    }

    /// The checks before mount (the node budget at this offer count, the art within its deadline), applied the same way.
    @MainActor
    static func applyBeforeMount(to layout: inout PresentationLayout, offerCount: Int, deadline: TimeInterval = 3.0,
                                 presentation: String? = nil) async -> Verdict? {
        guard layout.sceneFallback == nil, let config = layout.config,
              let verdict = await beforeMount(config.root, offerCount: offerCount, deadline: deadline, fonts: config.assetFonts,
                                              presentation: presentation) else { return nil }
        layout.renderSceneFallback(reason: verdict.reason)
        layout.sceneFallbackSceneId = verdict.sceneId
        layout.sceneFallbackSceneLevel = verdict.sceneLevel
        layout.sceneFallbackLoadMs = verdict.loadMs
        return verdict
    }
}
#endif
