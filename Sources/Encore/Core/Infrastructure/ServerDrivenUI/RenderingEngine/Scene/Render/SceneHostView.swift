// The live scene: an SCNView with gestures, tilt and a display link that steps SceneCore and
// applies its poses. Runs the load beat (warm-up) before the scene becomes interactive.

#if canImport(UIKit) && canImport(SceneKit)
import CoreMotion
import SceneKit
import UIKit
import simd

@MainActor
final class SceneHostView: UIView, UIGestureRecognizerDelegate {
    let core: SceneCore
    let renderer: SceneKitRenderer
    let scnView = SCNView(frame: .zero, options: [SCNView.Option.preferredRenderingAPI.rawValue: SCNRenderingAPI.metal.rawValue])
    /// Called once the load beat ends and the scene is interactive.
    var onInteractive: (() -> Void)?
    /// Called when the scene must give way to its fallback (an error before the first interaction, §5).
    var onFallback: ((String) -> Void)?
    /// A downward swipe that began on the scene's top edge: the sheet's way out on a full-screen cover.
    var onExitSwipe: (() -> Void)?
    /// The play ended (torn down): its summary, once.
    var onSessionEnd: ((SceneSessionSummary) -> Void)?
    /// The scene handed the sheet on with `emit setState`.
    var handedOff = false
    private var loadMs: Int?
    private var exitPan: UIPanGestureRecognizer?
    /// The top share of the scene where a downward swipe leaves instead of reaching the scene.
    static let exitEdge: CGFloat = 0.15
    /// Set once this host fell back; a remount of a persisted host reads it and draws the fallback (P1-7).
    private(set) var fallbackReason: String?
    /// The host's SDUI state this session last saw (§16.5); survives a persisted host's re-mount.
    var lastSeenState: String?
    /// The offers the scene was built with (impressions report from these).
    var shownOffers: [Offer] = []
    private var pendingSdui: String?
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private let motion = CMMotionManager()
    private var restGravity: SIMD2<Double>?
    private var autoplay: SceneScriptPlayer?
    private var strokeNode: String?
    /// Whether the current stroke has touched its node yet (its first touch there begins it).
    private var strokeOnNode = false
    private var loadStarted: Date?
    /// Milliseconds from `beginLoad` to each stage of the load beat, in the order reached (the profile behind loadMs).
    private(set) var loadTimeline: [(stage: String, ms: Int)] = []
    private var torndown = false
    /// Fires once per offer rank whose card face was settled and half on screen for a second (D17).
    var onImpression: ((Int) -> Void)?
    private var faceTimers: [String: Double] = [:]
    private var lastYaw: [String: Float] = [:]
    /// Wall time a scripted walk has yet to step (DEBUG autoplay).
    private var scriptCarry = 0.0
    #if DEBUG
    private var reportTicks = 0
    #endif
    private var impressed: Set<Int> = []
    /// Cards a `handOff` flies onto their 2D elements (§10); the scene element points it at the 2D layer.
    let handOffFlight = SceneHandOffFlight()

    init(model: SceneModel, offers: [SceneOfferArt], autoplay: SceneInputScript? = nil) {
        core = SceneCore(model: model, offerCount: offers.count, logLimit: 512)
        renderer = SceneKitRenderer(core: core, offers: offers)
        self.autoplay = autoplay.map(SceneScriptPlayer.init)
        super.init(frame: .zero)
        let clear = model.environment.clearBackground
        backgroundColor = clear ? .clear : .black
        isOpaque = !clear
        // The scene is attached only once its lighting and textures are ready (P1-13); black until then.
        scnView.pointOfView = renderer.cameraNode
        scnView.backgroundColor = clear ? .clear : .black
        scnView.isOpaque = !clear
        // 2× is enough at 3× scale, and halves the MSAA cost on the oldest devices (M16).
        scnView.antialiasingMode = .multisampling2X
        scnView.rendersContinuously = true
        scnView.isPlaying = true
        scnView.preferredFramesPerSecond = Self.frameRate(maximum: UIScreen.main.maximumFramesPerSecond)
        renderer.frameInterval = 1 / Double(scnView.preferredFramesPerSecond)
        scnView.delegate = frameClock
        scnView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scnView)
        NSLayoutConstraint.activate([
            scnView.leadingAnchor.constraint(equalTo: leadingAnchor), scnView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scnView.topAnchor.constraint(equalTo: topAnchor), scnView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        installGestures()
        renderer.onError = { [weak self] code in self?.coreError(code) }
        renderer.onHandOff = { [weak self] targets, elementId, duration, ease in
            guard let self else { return }
            self.handOffFlight.begin(targets: targets, elementId: elementId, duration: duration, ease: ease, now: self.core.now)
            self.cardsHandedOff = true
            self.refreshAccessibility()
        }
        isAccessibilityElement = true
        accessibilityLabel = model.a11y?.label
        accessibilityTraits = .allowsDirectInteraction
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: - Accessibility

    /// The scene has handed its cards to the 2D layer: from then on VoiceOver should find that layer, not this view.
    private var cardsHandedOff = false
    private var announcedState: String?

    /// Whether the scene is announced: until it hands off, and again in any later state that takes input.
    nonisolated static func announcesScene(handedOff: Bool, stateTakesInput: Bool) -> Bool { !handedOff || stateTakesInput }

    private var stateTakesInput: Bool {
        core.model.machine.states[core.currentState]?.whileItems.contains { if case .input = $0 { return true } else { return false } } ?? false
    }

    private func refreshAccessibility() {
        let announced = Self.announcesScene(handedOff: cardsHandedOff, stateTakesInput: stateTakesInput)
        guard isAccessibilityElement != announced else { return }
        isAccessibilityElement = announced
        accessibilityElementsHidden = !announced
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.height > 0 { renderer.aspect = Double(bounds.width / bounds.height) }
        if loadStarted != nil, !torndown { showPoster() }
    }

    // MARK: - Load beat

    /// Warms every declared material and preset, waits out `load.minSeconds`, then starts the core.
    #if DEBUG
    /// The hosts loaded so far (weakly), for the DEBUG flow autoplay, which drives the one that plays the flow.
    private static var devHosts: [WeakSceneHost] = []
    static var devLoaded: [SceneHostView] { devHosts.compactMap(\.host).filter { !$0.isTornDown } }
    #endif

    func beginLoad() {
        #if DEBUG
        Self.devHosts.removeAll { $0.host == nil }
        Self.devHosts.append(WeakSceneHost(host: self))
        #endif
        guard loadStarted == nil else { return }
        loadStarted = Date()
        showLoadingIndicator()
        renderer.haptics.prepare()
        startMotion()
        startLink()
        // The beat ends once the studio cube and every texture are drawn off main, the warm-up has drawn
        // them once, SceneKit has prepared the scene and prefiltered its environment; or after 3 s, whichever comes first.
        let gate = SceneLoadGate(needs: 2) { [weak self] in self?.loadBeatEnded() }
        let renderer = self.renderer
        // Order matters (P1-13): every texture and the environment first (the PBR programs compile once with the
        // IBL in place), then the warm-up, prepared off the render loop, inserted over frames.
        renderer.prepareTextures { [weak self] in
            guard let self, !self.torndown else { return }
            self.markLoad("textures")
            // A refused mesh file is a scene that can't be drawn whole: the 2D default, before anything shows.
            if renderer.meshFailure != nil { return self.loadBeatEnded() }
            // The scene itself is prepared and shown first (match round 4, N9: a first-screen scene must not wait for
            // the warm-up); the warm-up is prepared next and inserted over frames before the beat ends.
            self.scnView.prepare([renderer.scene]) { _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.torndown else { return }
                    self.markLoad("scenePrepared")
                    self.attachScene()
                    SceneWarmUp.addEnvironmentProbe(to: renderer, prepare: { [weak self] objects, done in
                        guard let self else { return done() }
                        self.scnView.prepare(objects) { _ in MainDelivery.run(done) }
                    }, afterDraw: { [weak self] run in
                        guard let self else { return run() }
                        self.frameClock.afterDraws(3, run)
                    }) { [weak self] in self?.markLoad("environment"); gate.done() }
                    let warm = SceneWarmUp.build(for: renderer)
                    self.scnView.prepare([warm]) { _ in
                        DispatchQueue.main.async { [weak self] in
                            guard let self, !self.torndown else { return }
                            SceneWarmUp.insert(warm, into: renderer, afterDraw: { [weak self] run in
                                guard let self else { return run() }
                                self.frameClock.afterDraws(2, run)
                            }) { [weak self] in self?.markLoad("warmUp"); gate.done() }
                        }
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.markLoad("deadline")
            gate.force()
        }
    }

    private func markLoad(_ stage: String) {
        guard let loadStarted, !loadTimeline.contains(where: { $0.stage == stage }) else { return }
        loadTimeline.append((stage, Int(Date().timeIntervalSince(loadStarted) * 1000)))
    }

    /// The load beat is over (everything drawn once, or its 3 s ran out). A scene whose meshes are not all in falls
    /// back instead: it would play with pieces missing, and a mesh attached later would be geometry added mid-play.
    func loadBeatEnded() {
        guard !torndown, fallbackReason == nil else { return }
        markLoad("beatEnded")
        if renderer.meshesPending {
            let reason = renderer.meshFailure == nil ? "loadTimeout" : "assets"
            Logger.warn(.presentation, "[SCENE] \(renderer.meshFailure ?? "a mesh is still loading at the end of the load beat")")
            fallbackReason = reason
            hideLoadingIndicator()
            onFallback?(reason)
            return
        }
        attachScene()
        let elapsed = Date().timeIntervalSince(loadStarted ?? Date())
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, core.model.loadMinSeconds - elapsed)) { [weak self] in
            self?.becomeInteractive()
        }
    }

    private func attachScene() {
        guard scnView.scene == nil, !torndown else { return }
        scnView.scene = renderer.scene
        scnView.pointOfView = renderer.cameraNode
        hideLoadingIndicator()
        // The poster stays until SceneKit has drawn the scene twice, so no empty frame shows between them.
        if let poster = posterView {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poster.removeFromSuperview() }
            posterView = nil
        }
    }

    #if DEBUG
    /// DEBUG, with `SceneFramesOut`: appends this load's timeline to Documents/scene-load.json, for device timings.
    private func recordLoadTimeline() {
        guard SDUIDevConfig.launchArgumentValue("-SceneFramesOut") != nil,
              let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let file = dir.appendingPathComponent("scene-load.json")
        var rows = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [[String: Any]] ?? []
        var row: [String: Any] = ["scene": core.model.id, "writtenAt": Date().timeIntervalSince1970]
        for mark in loadTimeline { row[mark.stage] = mark.ms }
        rows.append(row)
        if let data = try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted]) { try? data.write(to: file) }
    }
    #endif

    // MARK: - Loading indicator

    /// The spinner's colour: the sheet's accent, set by the scene element before the load begins.
    var loadingTint: UIColor = .white
    private var loadingIndicator: SceneLoadingIndicator?

    /// Shown from mount until the scene is attached, so a cold load is never an empty stage. A poster covers it.
    private func showLoadingIndicator() {
        guard loadingIndicator == nil, posterView == nil, scnView.scene == nil, !torndown else { return }
        let indicator = SceneLoadingIndicator(tint: loadingTint)
        indicator.frame = bounds
        indicator.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(indicator)
        loadingIndicator = indicator
    }

    private func hideLoadingIndicator() {
        guard let indicator = loadingIndicator else { return }
        loadingIndicator = nil
        indicator.dismiss()
    }

    /// Internal for tests: whether the loading indicator is up.
    var isShowingLoadingIndicator: Bool { loadingIndicator != nil }

    // MARK: - Poster (§25.17)

    private var posterView: UIImageView?

    /// Internal for tests (SceneStalePosterTests).
    var posterURL: URL? {
        guard core.model.cachedPoster, bounds.width > 0, bounds.height > 0,
              let caches = StorageLocation.current.caches else { return nil }
        var hash: UInt64 = 1469598103934665603
        for byte in core.model.fingerprint { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        let name = String(format: "%016llx-%dx%d.png", hash, Int(bounds.width), Int(bounds.height))
        return caches.appendingPathComponent("EncoreScenePosters", isDirectory: true).appendingPathComponent(name)
    }

    private func showPoster() {
        guard !torndown, posterView == nil, scnView.scene == nil, let url = posterURL,
              let data = try? Data(contentsOf: url), let image = UIImage(data: data, scale: window?.screen.scale ?? 3) else { return }
        let view = UIImageView(image: image)
        view.frame = bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.contentMode = .scaleToFill
        addSubview(view)
        posterView = view
        hideLoadingIndicator()
    }

    /// Keeps the settled frame for the next launch (only when none is kept for this scene and size).
    private func keepPoster() {
        guard let url = posterURL, !FileManager.default.fileExists(atPath: url.path), scnView.scene != nil else { return }
        let image = scnView.snapshot()
        DispatchQueue.global(qos: .utility).async {
            guard let data = image.pngData() else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    private func becomeInteractive() {
        guard !torndown, !core.isStarted else { return }
        loadMs = loadStarted.map { Int(Date().timeIntervalSince($0) * 1000) }
        markLoad("interactive")
        Logger.debug(.presentation, "[SCENE] load beat \(core.model.id): " + loadTimeline.map { "\($0.stage)=\($0.ms)ms" }.joined(separator: " "))
        #if DEBUG
        recordLoadTimeline()
        #endif
        if core.model.cachedPoster {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.keepPoster() }
        }
        core.start()
        if let pending = pendingSdui {
            pendingSdui = nil
            core.send(.sduiState(pending))
        }
        renderer.update()
        onInteractive?()
    }

    /// Wakes a sleeping clock (any input, an SDUI state change, a remount onto a window).
    func wake() {
        guard !torndown, window != nil else { return }
        link?.isPaused = false
    }

    /// The host's SDUI state, as SwiftUI sees it. Raises `sdui:<state>` only on a change (§16.5); a change
    /// during the load beat is replayed once the core starts.
    func observeSduiState(_ state: String) {
        guard let last = lastSeenState else {
            lastSeenState = state
            return
        }
        guard last != state else { return }
        lastSeenState = state
        if core.isStarted { core.send(.sduiState(state)) } else { pendingSdui = state }
        wake()
    }

    /// The core decides (§17.1, §18.3): before the first interaction it falls back and the host draws the
    /// fallback; after it, the core holds and the host keeps the last frame.
    private func coreError(_ code: String) {
        Logger.warn(.presentation, "[SCENE] error \(code)")
        guard fallbackReason == nil, let reason = Self.heldReason(code: code, coreReason: core.fallbackReason, held: core.held) else { return }
        fallbackReason = reason
        hideLoadingIndicator()
        onFallback?(reason)
    }

    /// A mounted scene that stopped holds its last frame whenever it stopped (amendment 1), so it reports a hold
    /// even after the first interaction, when the core logs no `fallback` line.
    nonisolated static func heldReason(code: String, coreReason: String?, held: Bool) -> String? {
        held ? (coreReason ?? code) : nil
    }

    private func startMotion() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 60
        motion.startDeviceMotionUpdates()
    }

    private func startLink() {
        guard link == nil else { return }
        // Through a weak proxy: a display link retains its target, which would keep this view alive forever.
        let l = CADisplayLink(target: SceneLinkProxy(self), selector: #selector(SceneLinkProxy.fire(_:)))
        Self.setRate(l, polling: false, maximum: window?.screen.maximumFramesPerSecond ?? UIScreen.main.maximumFramesPerSecond)
        l.add(to: .main, forMode: .common)
        link = l
    }

    // MARK: - Rate-independent rules (the clock may tick at 60 or 120 Hz)

    /// How far the tilt's rest pose drifts toward the device in `dt`: 1 % a frame at 60 Hz, the same per second at any rate.
    nonisolated static func tiltDrift(dt: Double) -> Double { 1 - pow(0.99, max(dt, 0) * 60) }

    /// A card counts as settled while it turns under 60° a second (1° a frame at 60 Hz), at any frame rate.
    nonisolated static func isSettled(yawDelta: Float, dt: Double) -> Bool {
        abs(yawDelta) < Float(60 * max(dt, 1.0 / 240))
    }

    /// How many fixed `dt` steps a scripted walk takes after `elapsed` wall seconds, carrying the remainder; at most 4,
    /// so a long hitch drops its backlog instead of fast-forwarding.
    nonisolated static func scriptSteps(elapsed: Double, dt: Double, carry: inout Double) -> Int {
        guard dt > 0 else { return 0 }
        carry += elapsed
        let due = Int((carry + 1e-9) / dt)
        guard due <= 4 else { carry = 0; return 4 }
        carry -= Double(due) * dt
        return due
    }

    /// The display's full rate (120 on ProMotion): a fixed 60 halved the motion on those screens. 60 when unknown.
    nonisolated static func frameRate(maximum: Int) -> Int { maximum > 0 ? maximum : 60 }

    /// The clock's rate range: up to the display's full rate, never below 60 while the scene moves.
    @available(iOS 15.0, *)
    nonisolated static func frameRange(maximum: Int) -> CAFrameRateRange {
        let top = Float(frameRate(maximum: maximum))
        return CAFrameRateRange(minimum: min(60, top), maximum: top, preferred: top)
    }

    fileprivate func tick(_ l: CADisplayLink) {
        let raw = lastTimestamp == 0 ? 1.0 / 60 : l.timestamp - lastTimestamp
        lastTimestamp = l.timestamp
        tickTilt(dt: min(max(raw, 0), 0.25))
        #if DEBUG
        if let autoplay, !autoplay.isFinished {
            // The scripted walk uses the script's fixed dt (so the video matches the parity log), stepped as often as
            // wall time allows: real speed at any tick rate.
            for _ in 0..<Self.scriptSteps(elapsed: max(raw, 0), dt: autoplay.script.dt, carry: &scriptCarry) {
                if autoplay.prepareTick(core) { core.step(autoplay.script.dt) }
            }
        } else {
            core.step(min(max(raw, 0), 1.0 / 20))
        }
        #else
        core.step(min(max(raw, 0), 1.0 / 20))
        #endif
        renderer.update()
        handOffFlight.step(now: core.now, nodes: renderer.nodes, view: scnView)
        #if DEBUG
        // A sheet can stay open after the walk (the 2D gifts screen), so the record is also refreshed as it plays.
        reportTicks += 1
        if reportTicks % 300 == 0 {
            SceneFrameReport.write(model: core.model, samples: frameClock.samples(),
                                   rate: scnView.preferredFramesPerSecond, screenMax: window?.screen.maximumFramesPerSecond ?? 0)
        }
        #endif
        // Wall time for the 1 s rule, so the slow poll below still counts (bounded against a long hitch).
        checkImpressions(dt: min(max(raw, 0), 0.25))
        frameClock.state = core.isStarted ? core.currentState : "load"
        if core.currentState != announcedState {
            announcedState = core.currentState
            refreshAccessibility()
        }
        // Nothing moving (after the hand-off, under the 2D pager): stop drawing until something does (P2-17).
        let idle = core.isStarted && (core.held || (core.isVisuallyIdle && renderer.effects.isEmpty))
        if scnView.isPlaying == idle {
            scnView.isPlaying = !idle
            scnView.rendersContinuously = !idle
        }
        // With nothing timed either, the clock itself sleeps until an input wakes it (P2-12). A face still
        // counting towards its impression keeps it awake, or the impression would stall (round 4 P2-1).
        let impressionCounting = faceTimers.values.contains { $0 > 0 }
        let canSleep = idle && !impressionCounting && (core.held || core.hasNoPendingTimers) && (autoplay?.isFinished ?? true)
        if canSleep, impressionsPending {
            // A face not yet impressed may come on screen with no input (a scroll back, a sheet uncovering it):
            // poll slowly instead of sleeping, so it is counted (round 6 P2-2).
            setPolling(true)
        } else if canSleep {
            link?.isPaused = true
        } else {
            setPolling(false)
        }
    }

    /// Some shown card's offer has not been impressed yet.
    private var impressionsPending: Bool {
        onImpression != nil && core.instances.contains { $0.primitive == "card" && $0.offerIndex.map { !impressed.contains($0) } ?? false }
    }

    private var polling = false

    private func setPolling(_ on: Bool) {
        guard polling != on, let link else { return }
        polling = on
        Self.setRate(link, polling: on, maximum: window?.screen.maximumFramesPerSecond ?? UIScreen.main.maximumFramesPerSecond)
    }

    /// The clock's rate: the display's full rate while the scene moves, a slow poll otherwise. Rate ranges are
    /// iOS 15; before that a fixed rate (scenes play only from iOS 17, so that path never runs a scene).
    private static func setRate(_ link: CADisplayLink, polling: Bool, maximum: Int) {
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = polling ? CAFrameRateRange(minimum: 4, maximum: 10, preferred: 8) : frameRange(maximum: maximum)
        } else {
            link.preferredFramesPerSecond = polling ? 8 : frameRate(maximum: maximum)
        }
    }

    /// Per-state frame times from SceneKit's own render loop.
    let frameClock = SceneFrameClock()

    /// D17: a card face toward the camera, settled (turning under 60° a second), at least 50% on
    /// screen, for 1 s, counts as presented, once per offer.
    private func checkImpressions(dt: Double) {
        // Not during the load beat: nothing is interactive or settled yet (round 4 P2-2).
        guard onImpression != nil, core.isStarted, bounds.width > 0, window != nil else { return }
        for inst in core.instances where inst.primitive == "card" {
            guard let rank = inst.offerIndex, !impressed.contains(rank), let node = renderer.nodes[inst.key] else { continue }
            let pose = core.pose(inst.key)
            let toCamera = simd_normalize(renderer.cameraRig.simdWorldPosition - node.simdWorldPosition)
            let c2 = node.simdWorldTransform.columns.2
            let plusZ = simd_normalize(SIMD3<Float>(c2.x, c2.y, c2.z))
            let backToward = simd_dot(plusZ, toCamera) > 0.5
            let faceToward = renderer.dissolved.contains(inst.key) ? backToward : simd_dot(-plusZ, toCamera) > 0.5
            let yaw = Float(pose.rotation.y)
            let settled = Self.isSettled(yawDelta: yaw - (lastYaw[inst.key] ?? yaw), dt: dt)
            lastYaw[inst.key] = yaw
            guard pose.visible, pose.opacity >= 0.5, faceToward, settled, visibleFraction(node) >= 0.5 else {
                faceTimers[inst.key] = 0
                continue
            }
            let t = (faceTimers[inst.key] ?? 0) + dt
            faceTimers[inst.key] = t
            if t >= 1 {
                impressed.insert(rank)
                faceTimers[inst.key] = nil
                onImpression?(rank)
            }
        }
    }

    private func visibleFraction(_ node: SCNNode) -> Double {
        let (lo, hi) = node.boundingBox
        let corners = [SCNVector3(lo.x, lo.y, 0), SCNVector3(hi.x, lo.y, 0), SCNVector3(lo.x, hi.y, 0), SCNVector3(hi.x, hi.y, 0)]
            .map { scnView.projectPoint(node.convertPosition($0, to: nil)) }
        guard let minX = corners.map({ CGFloat($0.x) }).min(), let maxX = corners.map({ CGFloat($0.x) }).max(),
              let minY = corners.map({ CGFloat($0.y) }).min(), let maxY = corners.map({ CGFloat($0.y) }).max() else { return 0 }
        let rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        let area = rect.width * rect.height
        guard area > 0 else { return 0 }
        // On screen, not only inside the view: a host scrolled off or clipped by the window doesn't count.
        guard let window else { return 0 }
        let visible = scnView.convert(window.bounds, from: window).intersection(scnView.bounds)
        let inside = rect.intersection(visible)
        return inside.isNull ? 0 : Double(inside.width * inside.height / area)
    }

    private func tickTilt(dt: Double) {
        guard let g = motion.deviceMotion?.gravity else { return }
        let now = SIMD2(g.x, g.y)
        var rest = restGravity ?? now
        rest += (now - rest) * Self.tiltDrift(dt: dt)
        restGravity = rest
        let d = now - rest
        // Gravity components to degrees of tilt, relative to the slowly drifting rest pose.
        core.send(.tilt(xDegrees: asin(min(max(d.x, -1), 1)) * 180 / .pi, yDegrees: asin(min(max(d.y, -1), 1)) * 180 / .pi))
    }

    /// Stops the clock, the motion feed and every particle system (C26: particles stop before nodes go).
    func teardown() {
        guard !torndown else { return }
        torndown = true
        handOffFlight.reset()
        reportSession()
        link?.invalidate()
        link = nil
        motion.stopDeviceMotionUpdates()
        renderer.teardown()
        renderer.haptics.shutdown()
        scnView.isPlaying = false
        scnView.scene = nil
        // The poster is a frozen frame of this scene; with no scene left to replace it, it must go too.
        posterView?.removeFromSuperview()
        posterView = nil
        hideLoadingIndicator()
    }

    var isTornDown: Bool { torndown }

    /// One `sdk_scene_session` per play that began loading. A load cut short reports the time it ran.
    private func reportSession() {
        #if DEBUG
        SceneFrameReport.write(model: core.model, samples: frameClock.samples(),
                               rate: scnView.preferredFramesPerSecond, screenMax: window?.screen.maximumFramesPerSecond ?? 0)
        #endif
        guard let loadStarted, let onSessionEnd else { return }
        let load = loadMs ?? Int(Date().timeIntervalSince(loadStarted) * 1000)
        onSessionEnd(.mounted(model: core.model, entered: renderer.enteredStates, metrics: frameClock.summary(),
                              held: fallbackReason.map(ScenePreflight.fallbackReason), handedOff: handedOff, loadMs: load))
        self.onSessionEnd = nil
    }

    /// True once a scripted autoplay (debug and harness runs) has played its last step.
    var isAutoplayFinished: Bool { autoplay?.isFinished ?? true }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        guard !torndown else { return }
        if let screen = newWindow?.screen {
            scnView.preferredFramesPerSecond = Self.frameRate(maximum: screen.maximumFramesPerSecond)
            renderer.frameInterval = 1 / Double(scnView.preferredFramesPerSecond)
            if !polling, let link { Self.setRate(link, polling: false, maximum: screen.maximumFramesPerSecond) }
        }
        renderer.haptics.setActive(newWindow != nil)
        if newWindow == nil {
            link?.isPaused = true
            motion.stopDeviceMotionUpdates()
        } else {
            link?.isPaused = false
            if loadStarted != nil { startMotion() }
        }
    }

    // MARK: - Gestures

    private func installGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        let press = UILongPressGestureRecognizer(target: self, action: #selector(handlePress(_:)))
        press.minimumPressDuration = 0
        press.cancelsTouchesInView = false
        let exit = UIPanGestureRecognizer(target: self, action: #selector(handleExitPan(_:)))
        exitPan = exit
        pan.require(toFail: exit)
        for g in [tap, pan, press, exit] as [UIGestureRecognizer] {
            g.delegate = self
            scnView.addGestureRecognizer(g)
        }
    }

    /// The scene's own tap, pan and press run together; another view's gesture (the sheet's dismiss pan)
    /// does not run alongside the scene's pan (round 6 P2-7).
    nonisolated func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // UIKit asks on main; a call from anywhere else gets a no rather than a trap.
        guard Thread.isMainThread else { return false }
        // swiftlint:disable:next no_assume_isolated
        return MainActor.assumeIsolated {
            guard g is UIPanGestureRecognizer else { return true }
            return other.view === scnView
        }
    }

    /// The pan starts only in a state that takes a drag or stroke, and a drag only along its own axis, so a
    /// vertical swipe over a horizontal shelf still reaches the sheet.
    override nonisolated func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard Thread.isMainThread else { return false }
        // swiftlint:disable:next no_assume_isolated
        return MainActor.assumeIsolated {
            if g === exitPan, let pan = g as? UIPanGestureRecognizer {
                return onExitSwipe != nil && Self.isExitSwipe(start: pan.location(in: scnView), velocity: pan.velocity(in: scnView),
                                                               height: scnView.bounds.height)
            }
            guard let pan = g as? UIPanGestureRecognizer else { return true }
            guard let state = core.model.machine.states[core.currentState] else { return false }
            let velocity = pan.velocity(in: scnView)
            for item in state.whileItems {
                switch item {
                case .input(.stroke(_, let from, let to, _, _, _)):
                    // Along its own axis only, as a drag: a stroke that may begin mid-gesture must not take a swipe
                    // across it (a sheet's swipe down over a horizontal seal).
                    return Self.strokeTakes(velocity: velocity, from: from, to: to)
                case .input(.drag(_, let axis, _, _, _, _, _)):
                    return axis == "y" ? abs(velocity.y) >= abs(velocity.x) : abs(velocity.x) >= abs(velocity.y)
                default: continue
                }
            }
            return false
        }
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        wake()
        guard autoplay?.isFinished ?? true else { return }
        core.send(.tap(hit: renderer.hitInstance(at: g.location(in: scnView), in: scnView)))
    }

    @objc private func handlePress(_ g: UILongPressGestureRecognizer) {
        wake()
        guard autoplay?.isFinished ?? true else { return }
        switch g.state {
        case .began: core.send(.pressBegan)
        case .ended, .cancelled, .failed: core.send(.pressEnded)
        default: break
        }
    }

    /// Whether a pan moving at `velocity` is along a stroke from `from` to `to` (vertical when u doesn't change).
    nonisolated static func strokeTakes(velocity: CGPoint, from: (Double, Double), to: (Double, Double)) -> Bool {
        abs(to.0 - from.0) < 1e-9 ? abs(velocity.y) >= abs(velocity.x) : abs(velocity.x) >= abs(velocity.y)
    }

    /// Began in the top `exitEdge` of the scene, moving down more than sideways.
    nonisolated static func isExitSwipe(start: CGPoint, velocity: CGPoint, height: CGFloat) -> Bool {
        height > 0 && start.y <= height * exitEdge && velocity.y > 0 && velocity.y >= abs(velocity.x)
    }

    @objc private func handleExitPan(_ g: UIPanGestureRecognizer) {
        guard g.state == .ended, g.translation(in: scnView).y > 80 else { return }
        onExitSwipe?()
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        wake()
        guard autoplay?.isFinished ?? true, let state = core.model.machine.states[core.currentState] else { return }
        let point = g.location(in: scnView)
        for case let .input(.stroke(node, from, _, _, _, _)) in state.whileItems {
            switch g.state {
            case .began, .changed:
                if g.state == .began {
                    strokeNode = core.resolve(node).first
                    strokeOnNode = false
                }
                // Sent as measured: the core reads u (or v for a vertical stroke) itself (§16.13, §17.3). A finger that
                // lands off the seal and slides onto it begins where it first touches the seal, as on Android.
                if let key = strokeNode, let uv = renderer.localUV(of: point, on: key, in: scnView) {
                    core.send(strokeOnNode ? .strokeMoved(u: uv.0, v: uv.1) : .strokeBegan(u: uv.0, v: uv.1))
                    strokeOnNode = true
                }
            default:
                core.send(.strokeEnded)
                strokeNode = nil
                strokeOnNode = false
            }
            return
        }
        let t = g.translation(in: scnView), v = g.velocity(in: scnView)
        switch g.state {
        case .began: core.send(.dragBegan)
        case .changed: core.send(.dragMoved(dx: Double(t.x), dy: Double(t.y)))
        case .ended:
            core.send(.dragMoved(dx: Double(t.x), dy: Double(t.y)))
            core.send(.dragEnded(vx: Double(v.x), vy: Double(v.y)))
        default:
            // A cancelled drag never flings (P2-10).
            core.send(.dragEnded(vx: 0, vy: 0))
        }
    }

    override func accessibilityActivate() -> Bool {
        wake()
        core.send(.accessibilityActivate)
        return true
    }
}

/// Records each rendered frame's duration under the scene state it was drawn in, from SceneKit's render
/// loop (the field version of the prototype's frame clock). Called on the render thread, so it locks.
final class SceneFrameClock: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var last: TimeInterval?
    private var current = "load"
    private var frames: [String: [Double]] = [:]

    var state: String {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set {
            lock.lock()
            if current != newValue { last = nil }
            current = newValue
            lock.unlock()
        }
    }

    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        // A gap past half a second is the view paused, not a frame.
        if let last, time > last, time - last < 0.5 { frames[current, default: []].append(time - last) }
        last = time
    }

    private var drawWaiters: [(remaining: Int, run: @MainActor () -> Void)] = []

    /// Runs `run` on main once SceneKit has finished `count` more frames: what the main thread changed before the
    /// call is then on screen (one frame can still carry the previous transaction, so callers pass 2).
    func afterDraws(_ count: Int, _ run: @escaping @MainActor () -> Void) {
        lock.lock(); defer { lock.unlock() }
        drawWaiters.append((max(1, count), run))
    }

    func renderer(_ renderer: SCNSceneRenderer, didRenderScene scene: SCNScene, atTime time: TimeInterval) {
        lock.lock()
        guard !drawWaiters.isEmpty else { return lock.unlock() }
        drawWaiters = drawWaiters.map { ($0.remaining - 1, $0.run) }
        let due = drawWaiters.filter { $0.remaining <= 0 }.map(\.run)
        drawWaiters.removeAll { $0.remaining <= 0 }
        lock.unlock()
        for run in due { MainDelivery.run(run) }
    }

    /// Every frame time in seconds, per state, in the order drawn (for measuring a whole play).
    func samples() -> [String: [Double]] {
        lock.lock(); defer { lock.unlock() }
        return frames
    }

    /// Per state: frames, p95 and max ms, frames over 33 ms, and % over 16.7 ms (1.5 ms timer jitter allowed).
    func summary() -> [String: [String: Double]] {
        lock.lock(); let snapshot = frames; lock.unlock()
        var out: [String: [String: Double]] = [:]
        for (state, times) in snapshot where !times.isEmpty {
            let sorted = times.sorted()
            out[state] = [
                "frames": Double(times.count),
                "p50Ms": (sorted[Int(Double(sorted.count - 1) * 0.5)] * 10_000).rounded() / 10,
                "p95Ms": (sorted[Int(Double(sorted.count - 1) * 0.95)] * 10_000).rounded() / 10,
                "maxMs": ((sorted.last ?? 0) * 10_000).rounded() / 10,
                "over33Ms": Double(times.filter { $0 > 0.0333 }.count),
                "pctOver16_7Ms": (Double(times.filter { $0 > 0.0182 }.count) / Double(times.count) * 1000).rounded() / 10,
            ]
        }
        return out
    }
}

/// Breaks the display link's retain of the host view.
private final class SceneLinkProxy: NSObject {
    weak var host: SceneHostView?
    init(_ host: SceneHostView) { self.host = host }

    @objc func fire(_ link: CADisplayLink) {
        guard let host else { return link.invalidate() }
        // The link runs on the main run loop; a tick from anywhere else is dropped, never a trap.
        guard Thread.isMainThread else { return }
        // swiftlint:disable:next no_assume_isolated
        MainActor.assumeIsolated { host.tick(link) }
    }
}

/// Counts the load beat's prerequisites; runs `then` once, when all are done or when forced.
@MainActor
private final class SceneLoadGate {
    private var needs: Int
    private var fired = false
    private let then: () -> Void

    init(needs: Int, then: @escaping () -> Void) {
        self.needs = needs
        self.then = then
    }

    func done() {
        needs -= 1
        if needs <= 0 { force() }
    }

    func force() {
        guard !fired else { return }
        fired = true
        then()
    }
}

/// The derived warm-up (proposal §4.8): every declared material and preset is drawn once, tiny and
/// hidden, during the load beat, so no shader compiles or texture uploads on a beat.
@MainActor
enum SceneWarmUp {
    /// The warm node: every program the file can draw, tiny and hidden behind the scene. The real slot
    /// materials on their real geometry (the foil wrapper and seal included), opaque and half faded as
    /// the dolly fades them (P1-12), every texture per offer, the dissolve, sheen and rays programs, the
    /// sprites, and particle templates that really birth, a looping trail among them.
    static func build(for renderer: SceneKitRenderer) -> SCNNode {
        let warm = SCNNode()
        warm.name = "#warm"
        warm.position = SCNVector3(0, 0, -3)
        warm.scale = SCNVector3(0.01, 0.01, 0.01)
        for (key, node) in renderer.nodes.sorted(by: { $0.key < $1.key }) where node.geometry != nil {
            for faded in [1.0, 0.5] {
                // A clone shares geometry and materials, so it compiles exactly the programs the scene uses.
                let copy = node.clone()
                copy.enumerateHierarchy { n, _ in n.name = "#warm.\(key)" }
                copy.isHidden = false
                copy.opacity = CGFloat(faded)
                copy.position = SCNVector3Zero
                copy.castsShadow = node.castsShadow
                warm.addChildNode(copy)
            }
        }
        let plane = SCNPlane(width: 1, height: 1)
        func show(_ m: SCNMaterial, opacity: CGFloat = 1) {
            guard let g = plane.copy() as? SCNGeometry else { return }
            g.materials = [m]
            let n = SCNNode(geometry: g)
            n.opacity = opacity
            n.categoryBitMask = SceneKitRenderer.cardLight | SceneKitRenderer.packLight
            warm.addChildNode(n)
        }
        let model = renderer.core.model
        for (id, texture) in model.textures.sorted(by: { $0.key < $1.key }) {
            let ranks = texture.element != nil ? Array(0..<max(1, renderer.offers.count)) : [0]
            for rank in ranks {
                let m = SCNMaterial()
                m.lightingModel = .constant
                m.diffuse.contents = renderer.warmTexture(id, rank: rank).map(renderer.gpuTextures.contents(for:))
                show(m)
            }
        }
        // Each card's dissolve: its tiles (a card's tile program follows its back, sheen or none) and the face plane
        // the tiles uncover.
        for (key, tile) in renderer.tileMaterials.sorted(by: { $0.key < $1.key }) {
            guard let g = SceneKitRenderer.tileGrid(cols: 12, rows: 17, width: 1, height: 1.4).copy() as? SCNGeometry,
                  let dressed = tile.copy() as? SCNMaterial else { continue }
            // Dressed as the dissolve dresses it, with the back's textures as they are now.
            if let back = renderer.slotMaterial(key, "back") { SceneKitRenderer.dress(dressed, as: back) }
            g.materials = [dressed]
            warm.addChildNode(SCNNode(geometry: g))
            if let face = renderer.slotMaterial(key, "face") {
                let plane = SCNPlane(width: 1, height: 1.4)
                plane.cornerRadius = 0.06
                plane.materials = [face]
                let n = SCNNode(geometry: plane)
                n.categoryBitMask = SceneKitRenderer.cardLight
                warm.addChildNode(n)
            }
        }
        show(SceneKitRenderer.sheenMaterial())
        show(SceneKitRenderer.clearMaterial)
        // Every effect material, plain and tinted, as the effects build them (each at full and half opacity).
        for (m, geometry) in SceneKitRenderer.effectWarmMaterials(sprites: ["flare", "glow", "sheen"].map(renderer.sprite)) {
            for opacity in [1.0, 0.5] {
                guard let g = geometry.copy() as? SCNGeometry else { continue }
                g.materials = [m]
                let n = SCNNode(geometry: g)
                n.opacity = CGFloat(opacity)
                n.categoryBitMask = SceneKitRenderer.cardLight | SceneKitRenderer.packLight
                warm.addChildNode(n)
            }
        }
        let emitter = SCNNode()
        for (streaks, name) in [(false, "sparkle"), (true, "streak"), (false, "shard")] {
            let p = SceneKitRenderer.template(streaks: streaks, size: 0.001, life: 0.2, image: renderer.sprite(name))
            // A system that births nothing prepares nothing: a few real particles each.
            SceneKitRenderer.emitExactly(p, 8)
            emitter.addParticleSystem(p)
            if let alpha = p.copy() as? SCNParticleSystem {
                alpha.blendMode = .alpha
                emitter.addParticleSystem(alpha)
            }
        }
        // The spin's trail is a looping surface emitter: its first birth hitched the spin (50 ms).
        let trail = SceneKitRenderer.template(streaks: false, size: 0.001, life: 0.2, image: renderer.sprite("sparkle"))
        trail.loops = true
        trail.emissionDuration = 1
        trail.birthRate = 30
        trail.emitterShape = SCNBox(width: 0.9, height: 1.2, length: 0.01, chamferRadius: 0)
        trail.birthLocation = .surface
        emitter.addParticleSystem(trail)
        warm.addChildNode(emitter)
        return warm
    }

    /// The environment probe's node name, under the camera.
    static let environmentProbeName = "#warm.environment"

    /// Draws a prepared lit plane that changes no pixel so SceneKit prefilters `lightingEnvironment` (~400 ms of GPU) in
    /// the beat, not on the intro's first frame; `ready` runs once it is drawn, at once without an environment.
    static func addEnvironmentProbe(to renderer: SceneKitRenderer,
                                    prepare: @escaping @MainActor ([Any], @escaping @MainActor () -> Void) -> Void,
                                    afterDraw: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void,
                                    then ready: @escaping @MainActor () -> Void) {
        guard let probe = environmentProbe(for: renderer) else { return ready() }
        prepare([probe]) {
            renderer.cameraNode.addChildNode(probe)
            afterDraw {
                probe.removeFromParentNode()
                ready()
            }
        }
    }

    static func environmentProbe(for renderer: SceneKitRenderer) -> SCNNode? {
        guard renderer.scene.lightingEnvironment.contents != nil else { return nil }
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.metalness.contents = 1.0
        m.roughness.contents = 0.5
        m.transparency = 0.002
        // SceneKit drew this lit plane opaque whatever its transparency: a bright square for the whole prefilter (a black
        // one over a clear view). Scaled to black, added, alpha untouched: still a real lit draw, and no pixel changes.
        m.multiply.contents = UIColor.black
        m.blendMode = .add
        m.colorBufferWriteMask = [.red, .green, .blue]
        m.writesToDepthBuffer = false
        m.readsFromDepthBuffer = false
        let n = SCNNode(geometry: SCNPlane(width: 0.6, height: 0.6))
        n.geometry?.materials = [m]
        n.name = environmentProbeName
        n.position = SCNVector3(0, 0, -2.5)
        n.castsShadow = false
        n.categoryBitMask = SceneKitRenderer.cardLight | SceneKitRenderer.packLight
        return n
    }

    /// Inserts the prepared warm node a third at a time over three frames, then retires it after 1.6 s. `ready` runs
    /// once `afterDraw` reports the last third drawn, so a compile or upload lands inside the beat, not on the first beat.
    static func insert(_ warm: SCNNode, into renderer: SceneKitRenderer,
                       afterDraw: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void,
                       then ready: @escaping @MainActor () -> Void) {
        let holder = SCNNode()
        holder.position = warm.position
        holder.scale = warm.scale
        renderer.scene.rootNode.addChildNode(holder)
        let children = warm.childNodes
        let batches = 3
        let size = max(1, (children.count + batches - 1) / batches)
        for b in 0..<batches {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(b) / 60) {
                for child in children.dropFirst(b * size).prefix(size) {
                    child.removeFromParentNode()
                    holder.addChildNode(child)
                }
                if b == batches - 1 { afterDraw(ready) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            holder.enumerateHierarchy { n, _ in n.removeAllParticleSystems() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { holder.removeFromParentNode() }
        }
    }
}
#endif

#if DEBUG
private struct WeakSceneHost {
    weak var host: SceneHostView?
}
#endif

#if DEBUG
/// DEBUG only: with `SceneFramesOut` (a launch argument or UserDefaults key), a scene writes its whole frame record
/// to Documents/frames-<scene>.json as it plays and on teardown, and logs one line, for measuring a device.
enum SceneFrameReport {
    static func write(model: SceneModel, samples: [String: [Double]], rate: Int, screenMax: Int) {
        guard SDUIDevConfig.launchArgumentValue("-SceneFramesOut") != nil else { return }
        let ms = samples.filter { $0.key != "load" }.values.flatMap { $0 }.map { $0 * 1000 }
        guard !ms.isEmpty else { return }
        let sorted = ms.sorted()
        func pct(_ p: Double) -> Double { sorted[Int(Double(sorted.count - 1) * p)] }
        let budget = 1000 / Double(max(rate, 1))
        let row: [String: Any] = [
            // When it was written, so a measuring script can tell this launch's record from a previous one.
            "writtenAt": Date().timeIntervalSince1970,
            "scene": model.id, "viewFps": rate, "screenMaxFps": screenMax, "frames": ms.count,
            "seconds": ms.reduce(0, +) / 1000, "achievedFps": Double(ms.count) / max(ms.reduce(0, +) / 1000, 0.001),
            "p50Ms": pct(0.5), "p95Ms": pct(0.95), "p99Ms": pct(0.99), "maxMs": sorted.last ?? 0,
            // Over 1.5 budgets is a dropped frame at this rate; over 33 ms is visible at any rate.
            "dropped": ms.filter { $0 > budget * 1.5 }.count, "over33Ms": ms.filter { $0 > 33.4 }.count,
            "loadMaxMs": (samples["load"] ?? []).map { $0 * 1000 }.max() ?? 0,
            "perState": samples.mapValues { v in ["frames": v.count, "maxMs": (v.max() ?? 0) * 1000] },
        ]
        Logger.info(.presentation, "[SCENE] frames \(model.id) fps=\(rate) n=\(ms.count) p50=\(pct(0.5)) p95=\(pct(0.95)) p99=\(pct(0.99)) max=\(sorted.last ?? 0)")
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let data = try? JSONSerialization.data(withJSONObject: row, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: dir.appendingPathComponent("frames-\(model.id).json"))
    }
}
#endif

