// State behind one mounted trigger: runs the plug-in's pre-config gate, fetches the
// variant, presents, and reports impression / clicked / dismissed. Generic over the plug-in.

import Foundation
import Combine
import SwiftUI
import UIKit

/// `impression` timing, shared by every trigger.
internal enum TriggerViewed {
    /// How long a trigger must stay half visible before `impression` fires.
    static let defaultDwellNanoseconds: UInt64 = 1_000_000_000
}

@MainActor
internal final class TriggerHostModel<Plugin: TriggerPlugin>: ObservableObject {
    /// Declared, so the default getter never reflects over this class's fields.
    nonisolated(unsafe) let objectWillChange = ObservableObjectPublisher()


    /// What the view shows. Nil means render nothing.
    struct Shown: Equatable {
        let presentation: TriggerPresentation<Plugin.Model>
        let variant: TriggerVariant
    }

    struct Dependencies {
        /// The configured SDK's API client; nil before `configure()`.
        var client: @MainActor () -> HTTPClientProtocol?
        var sdkVersion: String
        /// The current user and language. A change refetches: the arm is assigned per
        /// user and the copy is served per language. Nil before `configure()`.
        var identity: @MainActor () -> TriggerIdentity?
        var storage: KeyValueStore
        var track: @MainActor (TriggerEvent) -> Void
        var now: @MainActor () -> Date
        /// Presents the regular sheet, under the given presentation id when there is one.
        var presentSheet: @MainActor (TriggerSheetRequest, _ presentationId: String?) async -> PresentationResult
        var cache: TriggerConfigCache
        /// Local days, for once-a-day `eligible_not_shown`.
        var calendar: Calendar = .autoupdatingCurrent
        /// How long the view must stay half visible before `impression` fires.
        var viewDwellNanoseconds: UInt64 = TriggerViewed.defaultDwellNanoseconds
        /// Whether the app is active: an auto tap fires only then, never while inactive (Control
        /// Center, a call banner, the app switcher) or in the background.
        var isActive: @MainActor () -> Bool = { true }
        /// Whether the app is in the background: an auto tap is not even armed then.
        var isInBackground: @MainActor () -> Bool = { false }
        /// How long a locked tap's hint shows.
        var hintNanoseconds: UInt64 = 1_500_000_000
        /// The device limits on presented looks, shared by every host.
        var limits: @MainActor () -> TriggerPresentationLimitStore = { .shared }
        /// Whether an Encore sheet or another presented look is up.
        var sheetUp: @MainActor () -> Bool = { OfferSheetCoordinator.isPresenting || PresentationWindow.isContainerPresented }
        /// Shows a presented look's container over the screen; false when there is no screen to show it on.
        var presentContainer: @MainActor (TriggerContainer) -> Bool = { PresentationWindow.presentContainer($0) }
        /// Takes the container down at once.
        var closeContainer: @MainActor () -> Void = { PresentationWindow.closeContainer() }
        /// The looks in view this foreground session, shared by every host.
        var appearances: @MainActor () -> TriggerAppearances = { .shared }
    }

    @DirectPublished private(set) var shown: Shown?
    /// A tap action is in flight.
    @DirectPublished private(set) var isActing = false
    /// The first refresh has ended, whatever it found: a slot waits for this before drawing.
    @DirectPublished private(set) var answered = false
    /// A refresh with a user has ended: only then does ``showingPublisher`` say anything.
    @DirectPublished private(set) var answeredForUser = false
    /// A locked tap's hint is showing.
    @DirectPublished private(set) var isHinting = false
    /// Hidden inside a slot: no impression, no auto tap and no not-shown report until shown again.
    var suppressed = false {
        didSet {
            guard suppressed != oldValue else { return }
            syncAppearance()
            if suppressed {
                dwellTask?.cancel()
                dwellTask = nil
                waitingUncovered = false
            } else {
                if isVisible { startDwellIfNeeded() }
                fireAutoTapIfNeeded()
            }
        }
    }

    /// The modes this host asks for: every one a mount can draw; inline only once a container closed, was
    /// held, or opened with `slot.whilePresented: inline` (for the app session); presented only for the
    /// claim handle's ``EncoreClaim/present()``.
    var presentations: TriggerPresentations = .mount
    /// No slot (the claim handle): a presented look shows without waiting for one to be seen.
    var presentsWithoutSlot = false
    /// Called once a presented look's container is on screen (the claim handle returns then).
    var onContainerShown: ((TriggerPresentationMode) -> Void)?
    /// Whether a null answer (a holdout, a hide, an unknown step) is reported. The claim handle's
    /// ``EncoreClaim/present()`` reports none: it says `noLook` instead.
    var reportsNullAnswers = true
    /// Called once a slotless host's container closed (and, after a tap, its sheet did): it is done.
    var onContainerEnded: (() -> Void)?
    /// Called when a presented look ended without showing (held, or nothing could show it).
    var onContainerHeld: ((TriggerPresentationLimit?) -> Void)?
    /// Where this host is with the presented look on show.
    private(set) var escalation: TriggerEscalation = .idle
    private var escalationTask: Task<Void, Never>?
    /// The look the container drew, kept while it is up so its events name it (the slot may draw the
    /// companion meanwhile, under `slot.whilePresented: inline`).
    private(set) var containerShown: Shown?
    /// A slot rule closed this placement's slot for the app session (`slot.afterClose: hidden`), kept in the
    /// shared limit store so a remount stays empty too: nothing drawn, nothing asked.
    private var slotClosed: Bool { deps.limits().isSlotClosed(placement: placement, userId: deps.identity()?.userId) }
    /// A container of this mount closed (the X, a swipe, escape, a tap, or removed): what the post-close
    /// re-ask draws is the episode's companion. A limit that held the look is not a close.
    private var containerClosed = false
    /// A holdout waiting to be seen: its experiment, reported once this mount's slot has been seen for
    /// the dwell, as an impression would be. The view measures the slot's line meanwhile.
    @DirectPublished private(set) var awaitsHoldoutExposure = false
    private var pendingHoldout: TriggerVariant?
    /// What each counted exposure carried, by exposure key, so its click or dismissal names the same
    /// slot phase. Bounded: a mount sees a few content keys a day.
    private var exposures: [String: Exposure] = [:]
    private struct Exposure {
        var slotPhase: String?
    }
    /// How many exposure records a mount keeps (tests lower it).
    var keptExposures = 16
    /// One motion clock per drawn content, so an entrance plays once per content and never on a refresh.
    let motionClocks = TriggerMotionClocks()

    /// Passed to every sheet this trigger opens, as `placement(...).publisherReward(_:)` would.
    var publisherReward: PublisherReward?
    /// The app's moment: on the gate's serve and on every sheet this trigger opens.
    private(set) var moment: Moment?
    private var momentTask: Task<Void, Never>?
    /// Passed to every sheet this trigger opens, as `placement(...).headline(_:)` / `.subheadline(_:)` would.
    var sheetText = TriggerSheetText()
    /// Gets each sheet's result once, after it closes, for a tap and an auto tap alike.
    var onResult: ((PresentationResult) -> Void)?

    let plugin: Plugin
    let placement: String
    let settings: TriggerMountSettings
    private(set) var appearance: AppearanceConfig?
    /// The mount's checked publisher values; not part of any request or cache key.
    private(set) var values: [String: String] = [:]
    /// The values as last passed, so an unchanged set is not checked (or logged) again.
    private var passedValues: [String: String] = [:]
    /// The app's slot text; not part of any request or cache key, and never sent.
    private(set) var texts: [TriggerTextSlot: String] = [:]
    /// The app's GiftsButton host state: in no request, cache key, store or tally; events and the debug log carry its status only.
    private(set) var hostState: GiftsButtonHostState?
    private var hintTask: Task<Void, Never>?
    private let deps: Dependencies
    private let dismissals: TriggerDismissals

    private var content: Plugin.Content?
    /// The last result this host presented from; the source of truth is the shared cache.
    private(set) var config: TriggerConfigResult<Plugin.Config>?
    /// Content keys this host already auto-tapped for the current user.
    private var autoTapped = Set<String>()
    /// Bumped only on a user or language change, so a tap result from before one is dropped.
    private var identityEpoch = 0
    /// Bumped per refresh, so a slower earlier refresh cannot overwrite a newer one.
    private var generation = 0
    /// The identity the shown look was loaded for: a container shows only for that one.
    private var loadedIdentity: TriggerIdentity?
    /// What this mount counted: a slot look's content key for its current appearance (dropped when the
    /// appearance ends, so the next one counts again), and a holdout's exposure once per mount.
    private var viewed = Set<String>()
    /// Step and content keys reported to the plug-in (``TriggerPlugin/impressed``, the gifts button's tally): once per mount.
    private var tallied = Set<String>()
    /// The slot look's appearance this mount is part of now (``TriggerAppearances``); nil while nothing is in sight.
    private var appearing: TriggerAppearances.Key?
    /// The ``TriggerAppearances/session`` that ``appearing`` belongs to.
    private var appearanceSession: Int?
    /// When this mount started loading (built, or started again): its first appearance continues a look that
    /// ended within the grace before it, however long the load took. Cleared once it joins one.
    private var loadingSince: Date?
    /// When this mount first drew a look: only a look in sight within the grace of drawing is the load's continuation
    /// (a host built early and brought into sight later, a list prefetching a row, is not a remount).
    private var drawnAt: Date?
    /// ``slotPhase`` when ``shown`` was drawn: a companion that stays on screen after the container closes is the
    /// same look (as on Android and web), though ``slotPhase`` now reads `afterClose`.
    private var drawnSlotPhase: String?
    /// ``appearing`` and its store, for `deinit`: a host freed without ``stop()`` must not hold the appearance open.
    nonisolated(unsafe) private var openAppearance: (store: TriggerAppearances, key: TriggerAppearances.Key, now: @MainActor () -> Date)?
    /// This host's mount in ``TriggerAppearances``: an object of its own, kept alive by `deinit`'s cleanup until it
    /// runs, so a host allocated at a freed host's address can never be taken for it.
    private let mountToken = MountToken()
    private final class MountToken: Sendable {}
    private var mount: ObjectIdentifier { ObjectIdentifier(mountToken) }
    private var isVisible = false
    /// An Encore sheet (or another modal) is over the trigger, as its view last measured.
    private var isCovered = false
    /// An Encore offer sheet is showing (its notification), for a mount with no view to measure (a custom claim).
    private var isSheetShowing = false
    private var dwellTask: Task<Void, Never>?
    private var refreshAtTask: Task<Void, Never>?
    private var regateTask: Task<Void, Never>?
    private var staleTask: Task<Void, Never>?
    /// The held offers expired: the next appear, foreground or tap runs the gate first.
    private(set) var isStale = false
    /// The auto tap in flight. Cancelled when the view goes away or the user changes, so a
    /// pop waiting behind another sheet never opens one for a mount that is gone.
    private var autoTapTask: Task<Void, Never>?
    /// A pending auto tap's observers: it fires once the app is active, or is cancelled in the background.
    private var activeObservers: [NSObjectProtocol] = []
    /// Set by the view: whether it is at least half visible and uncovered right now.
    var visibilityCheck: (@MainActor () -> Bool)?
    /// `dwellTask` is checking for a cover to go, not timing a dwell.
    private var waitingUncovered = false
    /// The offers the shown item stands for may be gone (new targeting, an evicted set):
    /// taps wait for the gate that runs next.
    private(set) var regatePending = false
    /// The last gate answered nothing to show (no offers), not an unavailable sheet or a failure.
    private var gateFoundNothing = false
    /// The re-gate started for changed offers. ``regatePending`` clears when the newest
    /// refresh, whichever started it, completes.
    private var heldRegate: Task<Void, Never>?
    /// Its view went away (``stop()``) and has not appeared again (``start()``): notifications
    /// leave it alone, so a host off screen never loads, re-arms its timers or pops a sheet.
    private(set) var isStopped = false
    /// Until its view first appears (``start()``), no notification loads the host: a mount below
    /// the fold or a view not yet in a window sends nothing.
    private(set) var hasAppeared = false

    /// Re-presents when any host of this trigger on this device is dismissed.
    nonisolated(unsafe) private var dismissObserver: NSObjectProtocol?
    /// Runs the gate again when the claim log changes, for a plug-in that asks.
    nonisolated(unsafe) private var claimLogObserver: NSObjectProtocol?
    /// DEBUG: redraws when the demo edits a string.
    nonisolated(unsafe) private var debugStringsObserver: NSObjectProtocol?
    /// The impression dwell runs only while the app is active: resigning stops it, becoming active starts it afresh.
    nonisolated(unsafe) private var appStateObservers: [NSObjectProtocol] = []

    init(plugin: Plugin, placement: String, settings: TriggerMountSettings = TriggerMountSettings(), appearance: AppearanceConfig? = nil, dependencies: Dependencies) {
        self.plugin = plugin
        self.placement = placement
        self.settings = settings
        self.appearance = appearance
        self.deps = dependencies
        self.loadingSince = dependencies.now()
        self.dismissals = TriggerDismissals(trigger: Plugin.dismissalTrigger, storage: dependencies.storage)
        let id = Plugin.dismissalTrigger
        dismissObserver = NotificationCenter.default.addObserver(
            forName: .encoreTriggerDismissed, object: nil, queue: nil
        ) { [weak self] note in
            guard note.userInfo?["trigger"] as? String == id else { return }
            MainDelivery.run {
                guard let self, !self.isStopped else { return }
                self.reevaluate()
            }
        }
        #if DEBUG
        debugStringsObserver = NotificationCenter.default.addObserver(forName: .encoreTriggerDebugStringsChanged, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.reevaluate() }
        }
        #endif
        let center = NotificationCenter.default
        appStateObservers = [
            // An alert, a call banner or Control Center stops the dwell but not the appearance: the button never
            // left the screen. Only the background (a new session) starts a new appearance.
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainDelivery.run { self?.cancelDwell() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainDelivery.run {
                    guard let self else { return }
                    self.escalateIfNeeded()
                    self.syncAppearance()
                    guard self.isVisible else { return }
                    self.startDwellIfNeeded()
                }
            },
            // A sheet over the trigger ends its appearance; closing it, the look is seen anew.
            center.addObserver(forName: .encoreSheetShowingDidChange, object: nil, queue: .main) { [weak self] note in
                let showing = note.userInfo?["presentationId"] != nil
                MainDelivery.run {
                    guard let self else { return }
                    self.isSheetShowing = showing
                    self.syncAppearance()
                    // A mount with no view to measure hears of the close only here.
                    if !showing, self.isVisible { self.startDwellIfNeeded() }
                }
            },
        ]
        if Plugin.regatesOnClaimLogChange {
            claimLogObserver = NotificationCenter.default.addObserver(forName: .encoreClaimLogDidChange, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor in self?.notifiedRefresh() }
            }
        }
    }

    deinit {
        dismissObserver.map(NotificationCenter.default.removeObserver)
        claimLogObserver.map(NotificationCenter.default.removeObserver)
        debugStringsObserver.map(NotificationCenter.default.removeObserver)
        activeObservers.forEach(NotificationCenter.default.removeObserver)
        appStateObservers.forEach(NotificationCenter.default.removeObserver)
        if let (store, key, now) = openAppearance {
            let token = mountToken
            Task { @MainActor in store.end(key, mount: ObjectIdentifier(token), now: now()) }
        }
    }

    // MARK: - Loading

    /// Runs the plug-in's gate, then reads the variant from the shared cache (fetched once
    /// per trigger, placement and identity) only when something could show: the fetch
    /// assigns the arm, so a user with nothing to show is never counted as exposed.
    /// Runs on appear and on every foreground.
    func refresh() async { await refresh(forTap: false) }

    /// `forTap`: a tap's fresh gate on an expired set, which runs even in a slot closed for the session.
    private func refresh(forTap: Bool) async {
        generation += 1
        let current = generation
        gateFoundNothing = false
        // Only an answer for a user counts for `showingPublisher`, on every return below.
        var hadUser = deps.identity() != nil
        // The newest gate to finish, and only that one, lifts a block on taps for changed offers.
        defer {
            if current == generation, !Task.isCancelled {
                regatePending = false
                answered = true
                if hadUser { answeredForUser = true }
                // An auto tap held back by the pending gate may go now.
                fireAutoTapIfNeeded()
            }
        }
        // Churn is not supported yet (its sheet runs the NCL intercept): nothing, no request, no event.
        guard settings.useCase != .reduceChurn else {
            TriggerLog.once("\(Plugin.id).churn", "\(Plugin.id) does not support the churn use case yet; rendering nothing")
            return clear()
        }
        guard var request = plugin.request(for: settings) else { return clear() }
        guard let identity = deps.identity() else {
            hadUser = false
            return turnedOff()
        }
        // The slot was closed for the session by its look's slot rule: nothing to ask, nothing to draw.
        guard !slotClosed || forTap else { return clear() }

        var prepareContext = TriggerPrepareContext(placement: placement, now: deps.now(), dismissed: dismissals.keys(now: deps.now()), settings: settings)
        prepareContext.serveContext = EncoreComponent(triggerId: Plugin.id).map { PlacementContext(moment: moment, component: $0) }
        let gate = await plugin.prepare(prepareContext)
        // Cancelled with its view: apply nothing (and so fire no auto tap).
        guard current == generation, !Task.isCancelled else { return }
        // `/config` assigns an arm to the user it names. If the user or language changed
        // during the gate, this content is not that user's: send nothing.
        guard deps.identity() == identity else { return deps.identity() == nil ? turnedOff() : clear() }
        loadedIdentity = identity
        switch gate {
        case .show(let content):
            self.content = content
            request.state = plugin.state(content, context: prepareContext)
        case .nothing:
            gateFoundNothing = true
            return clear()
        case .notShown(let reason):
            clear()
            return reportNotShown(reason: reason, variant: nil, fields: plugin.notShownFields)
        }
        // The app draws its own view: no look to fetch, so no arm and no holdout.
        if let local = plugin.localConfig(for: settings) {
            config = .config(plugin.localVariant, local)
            return reevaluate()
        }

        request.tally = plugin.tally(for: request, placement: placement, now: deps.now())
        request.presentations = presentations
        // The server counts the gift days from the local date; the date joins the cache key.
        request.localDate = plugin.localDate(now: deps.now())
        var result = await cachedConfig(request, identity: identity, reason: request.state?.rawValue ?? "mount")
        // The result belongs to `identity`; a user who changed meanwhile gets their own. A slot closed
        // meanwhile (the X during the companion's fetch) draws nothing of it.
        guard deps.identity() == identity, current == generation, !Task.isCancelled else { return }
        guard !slotClosed || forTap else { return clear() }
        // The last guard: a look in a mode this request did not list is dropped, never drawn.
        if case .config(let variant, let loaded) = result, plugin.unrenderable(loaded, settings: settings) == nil,
           !presentations.allows(plugin.presented(loaded)?.mode) {
            TriggerLog.once("\(Plugin.id).mode.\(variant.variantId ?? "nil").\(presentations.wire)",
                            "\(Plugin.id) variant \(variant.variantId ?? "nil") is in a mode this mount did not ask for (\(presentations.wire)); rendering nothing")
            result = .nothing
        }
        config = result
        // Holdout means the experiment held this user out; a null template with no
        // experiment (nothing configured, kill switch) is not a counterfactual.
        // It carries the holdout's own experiment and never a variant: the user saw no arm.
        // Reported once the slot is seen for the dwell, as an impression would be, once per mount.
        if reportsNullAnswers, case .heldOut(let variant) = result, variant.experimentId != nil {
            pendingHoldout = TriggerVariant(variantId: nil, experimentId: variant.experimentId, locale: variant.locale, dayIndex: variant.dayIndex)
        } else {
            pendingHoldout = nil
        }
        awaitsHoldoutExposure = pendingHoldout != nil && !viewed.contains(holdoutKey)
        // The look's behavior hides it after a completion: never a holdout, once per completion here.
        if reportsNullAnswers, case .hidden(let variant) = result {
            reportHidden(variant: variant, completion: content.flatMap(plugin.completionKey))
        }
        // A step this SDK does not know chose nothing: reported as such, never as a holdout.
        if reportsNullAnswers, case .unknownStep(let variant) = result {
            reportNotShown(reason: TriggerWire.NotShownReason.unknownStep, variant: TriggerVariant(
                variantId: variant.variantId, experimentId: variant.experimentId, locale: variant.locale,
                step: variant.step, stepExperimentId: variant.stepExperimentId
            ), fields: TriggerEventFields())
        }
        if case .foreign(let variant, let trigger) = result {
            reportUnrenderable(
                TriggerUnrenderable(path: "trigger", detail: "\(trigger) is not a look \(Plugin.id) may draw"),
                variant: variant, layout: variant.servedLayout
            )
        }
        // A served look this SDK cannot draw is reported now, as the config is read, whatever the
        // content would show (as on Android).
        if case .config(let variant, let loaded) = result, let failure = plugin.unrenderable(loaded, settings: settings) {
            reportUnrenderable(failure, variant: variant, layout: variant.servedLayout)
        }
        reevaluate()
        // A holdout's exposure waits for the slot to be seen; a slot already in view starts timing now.
        if awaitsHoldoutExposure, isVisible { startDwellIfNeeded() }
    }

    /// `request`'s result from the shared cache, else one fetch.
    private func cachedConfig(_ request: TriggerRequest, identity: TriggerIdentity, reason: String) async -> TriggerConfigResult<Plugin.Config> {
        let key = TriggerConfigCache.Key(trigger: Plugin.id, request: request, placement: PlacementLabel.sanitized(placement), identity: identity)
        // Captures values, not this host: the shared fetch serves every host asking, so it
        // must not depend on the first one staying mounted.
        let (plugin, client, sdkVersion, placement) = (plugin, deps.client, deps.sdkVersion, placement)
        return await deps.cache.result(for: key) {
            await Self.fetchConfig(
                plugin: plugin, client: client(), request: request, sdkVersion: sdkVersion, placement: placement, identity: identity,
                reason: reason
            )
        }
    }

    /// `reason` (why this host asked) is for the DEBUG trace only.
    private static func fetchConfig(
        plugin: Plugin, client: HTTPClientProtocol?, request: TriggerRequest, sdkVersion: String, placement: String, identity: TriggerIdentity,
        reason: String
    ) async -> TriggerConfigResult<Plugin.Config> {
        guard let client else { return .failed }
        #if DEBUG
        EncoreDebugTrace.record("config.fetch", ["trigger": Plugin.id, "placement": placement, "layout": request.layout ?? "-", "reason": reason])
        #endif
        let fetch = await TriggerConfigLoader(client: client).load(
            Plugin.Template.self,
            trigger: Plugin.id,
            request: request,
            identity: identity,
            sdkVersion: sdkVersion,
            placement: placement,
            renders: Plugin.renders
        )
        return plugin.configResult(from: fetch)
    }

    /// The SDK user or language changed: drop the previous variant and content at once.
    /// The caller refreshes next. (`TriggerIdentityChange.post()` already emptied the cache.)
    func userChanged() {
        generation += 1
        config = nil
        // A new user gets their own answer; the device limits still hold. A slotless host was the
        // previous user's: it answers that nothing showed, and ends.
        let was = escalation
        endEscalation(closing: was == .showing)
        escalation = .idle
        containerImpressed = false
        containerShown = nil
        containerClosed = false
        exposures = [:]
        motionClocks.reset()
        // A holdout dwell running for the previous user is theirs.
        cancelDwell()
        if presentsWithoutSlot {
            if was == .waiting || was == .delaying { onContainerHeld?(nil) }
            if was != .idle { endWithoutSlot() }
        } else {
            presentations = .mount
        }
        appearing.map(leaveAppearance)
        viewed = []
        tallied = []
        autoTapped = []
        autoTapTask?.cancel()
        autoTapTask = nil
        heldRegate?.cancel()
        heldRegate = nil
        regatePending = false
        plugin.identityChanged()
        identityEpoch += 1
        isActing = false
        // The new user's answer is pending: say nothing until their refresh ends.
        answeredForUser = false
        clear()
    }

    func setAppearance(_ appearance: AppearanceConfig?) {
        guard appearance != self.appearance else { return }
        self.appearance = appearance
        reevaluate()
    }

    /// Redraws what is on show with the new values: no gate, no fetch, the same item.
    func setValues(_ values: [String: String]) {
        guard values != passedValues else { return }
        passedValues = values
        let checked = TriggerValues.mountValues(values)
        guard checked != self.values else { return }
        self.values = checked
        reevaluate()
    }

    /// Redraws what is on show with the new slot text: no gate, no fetch, the same item.
    func setTexts(_ texts: [TriggerTextSlot: String]) {
        guard texts != self.texts else { return }
        self.texts = texts
        reevaluate()
    }

    /// Redraws with the app's host state: no gate, no fetch. A new status may impress again (its
    /// content key changes); a new progress never does.
    func setHostState(_ state: GiftsButtonHostState?) {
        guard state != hostState else { return }
        if state?.status != hostState?.status {
            Logger.debug(.configuration, "[TRIGGER] \(Plugin.id) host status \(state?.status.rawValue ?? "none")")
            endHint()
        }
        hostState = state
        reevaluate()
    }

    /// The app's moment for this mount. A change serves again after 500 ms, so a counter that ticks
    /// sends one serve; with earliest-point serving off, the tap serves instead.
    func setMoment(_ moment: Moment?) {
        guard moment != self.moment else { return }
        self.moment = moment
        momentTask?.cancel()
        guard hasAppeared, !isStopped, ServeSwitches.current.earliestPoint else { return }
        // Taps stay open: a tap before the new serve lands misses the handle and serves again itself.
        momentTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.momentDebounceNs)
            guard !Task.isCancelled, self?.isStopped == false else { return }
            await self?.refresh()
        }
    }

    static var momentDebounceNs: UInt64 { 500_000_000 }

    /// Presents again against the current time, dismissals and appearance.
    func reevaluate() {
        guard case .config(let variant, let config) = config, let content else { return apply(nil) }
        let context = TriggerPresentContext(
            placement: placement, now: deps.now(), dismissed: dismissals.keys(now: deps.now()), appearance: appearance,
            settings: settings, portal: variant.portal, values: values, stringOverrides: Self.debugStringOverrides(placement),
            texts: texts, hostState: hostState
        )
        var presentation = plugin.present(content, config: config, context: context)
        presentation?.presented = plugin.presented(config)
        if let presentation, let failure = presentation.unrenderable {
            apply(nil)
            // The served look itself was reported when its config was read.
            guard plugin.unrenderable(config, settings: settings) == nil else { return }
            return reportUnrenderable(failure, variant: variant, layout: presentation.eventFields.layout)
        }
        apply(presentation.map { Shown(presentation: $0, variant: variant) })
        escalateIfNeeded()
    }

    /// The demo's text edits for `placement`; always empty in a release build.
    private static func debugStringOverrides(_ placement: String) -> [String: String] {
        #if DEBUG
        return TriggerDebugStrings.overrides(placement: placement)
        #else
        return [:]
        #endif
    }

    private func clear() {
        content = nil
        // Whatever held a holdout pending is gone with the content (a gate that found nothing, no user, the
        // SDK off): the exposure is decided by the next answer, never by an earlier one.
        pendingHoldout = nil
        awaitsHoldoutExposure = false
        apply(nil)
    }

    /// No identity (the SDK is off): a container on show closes with no limit written, a wait in flight
    /// ends unshown, and nothing is drawn. A slotless host answers and ends.
    func turnedOff() {
        guard deps.identity() == nil else { return }
        let was = escalation
        if was != .idle, was != .ended {
            endEscalation(closing: was == .showing)
            // A look already shown is not shown again once back on; one not yet shown may be.
            escalation = was == .showing ? .ended : .idle
            if presentsWithoutSlot {
                if was != .showing { onContainerHeld?(nil) }
                endWithoutSlot()
            } else if was == .showing {
                presentations = .inlineOnly
            }
        }
        clear()
    }

    private func apply(_ next: Shown?) {
        // The container draws the look it showed (kept apart as `containerShown`); what the slot draws
        // next waits for it to close, unless its slot rule draws the companion beside it.
        guard escalation != .showing || companionWhilePresented else { return }
        // A presented look giving way to the slot's own is a new thing to see, under the same key.
        let changedKey = next?.presentation.contentKey != shown?.presentation.contentKey
            || (next?.presentation.presented == nil) != (shown?.presentation.presented == nil)
        if next != shown {
            shown = next
            drawnSlotPhase = slotPhase
            if next != nil, drawnAt == nil { drawnAt = deps.now() }
        }
        let before = appearing
        syncAppearance()
        // A new appearance key on screen (the served step or slot phase changed, same content) needs its own dwell.
        let newAppearance = appearing != nil && appearing != before
        isStale = false
        scheduleRefreshAt()
        scheduleRegate()
        scheduleStale()
        if changedKey || newAppearance {
            dwellTask?.cancel()
            dwellTask = nil
            waitingUncovered = false
            if isVisible { startDwellIfNeeded() }
        }
        fireAutoTapIfNeeded()
    }

    /// `key`'s appearance: per identity (user and language), trigger, placement, slot phase and served step.
    private func appearanceKey(_ key: String) -> TriggerAppearances.Key {
        TriggerAppearances.Key(
            identity: deps.identity(), trigger: Plugin.id, placement: placement, slotPhase: drawnSlotPhase,
            step: shown?.variant.step, contentKey: key
        )
    }

    /// Joins or leaves the slot look's appearance: in sight is at least half on screen, uncovered, the app not
    /// in the background (inactive is still in sight). Leaving it lets this mount count the look's next appearance.
    private func syncAppearance() {
        let store = deps.appearances()
        if appearanceSession != store.session {
            // The app entered the background: the store forgot every appearance.
            if appearanceSession != nil, let appearing { viewed.remove(appearing.contentKey) }
            appearing = nil
            appearanceSession = store.session
        }
        var next: TriggerAppearances.Key?
        if let shown, shown.presentation.presented == nil, shown.presentation.slotHeight > 0,
           isVisible, !isCovered, !isSheetShowing, !suppressed, !isStopped, !deps.isInBackground() {
            next = appearanceKey(shown.presentation.contentKey)
        }
        guard next != appearing else { return }
        appearing.map(leaveAppearance)
        if let next {
            let now = deps.now()
            let since = drawnAt.map { (0...TriggerAppearances.remountGrace).contains(now.timeIntervalSince($0)) } == true ? loadingSince : nil
            store.begin(next, mount: mount, now: now, loadingSince: since)
            loadingSince = nil
        }
        appearing = next
        openAppearance = next.map { (store, $0, deps.now) }
    }

    private func leaveAppearance(_ key: TriggerAppearances.Key) {
        deps.appearances().end(key, mount: mount, now: deps.now())
        viewed.remove(key.contentKey)
        appearing = nil
        openAppearance = nil
    }

    private func fireAutoTapIfNeeded() {
        // Once per content key per mount, then the trigger's own (cross-mount) say. Never while hidden,
        // in the background, or for a view that went away; the next foreground's gate presents again.
        guard !suppressed, !isStopped, let shown, let target = shown.presentation.autoTap,
              !autoTapped.contains(shown.presentation.contentKey) else { return }
        // Locked is a held pop: the next present (ready or done) decides again.
        guard !plugin.isHostLocked(shown.presentation.model) else { return }
        // A tap in flight or a gate pending: not now (and no day claimed); the next present tries again.
        guard !isActing, !regatePending else { return }
        // In the background (a gate that finished there): never armed; the next foreground's gate arms it.
        guard !deps.isInBackground() else { return }
        // Not active yet (the gate runs at willEnterForeground, before the app is active): wait.
        guard deps.isActive() else { return waitUntilActive() }
        // Only after this item's impression counted (half on screen, uncovered, for the dwell): never for
        // a mount nobody saw. The impression fires it then.
        // Counted in this appearance: a new appearance waits for its own dwell.
        guard viewed.contains(shown.presentation.contentKey) else { return }
        autoTapped.insert(shown.presentation.contentKey)
        switch plugin.claimAutoTap(shown.presentation.model, target: target) {
        case .fire:
            let model = shown.presentation.model
            autoTapTask = Task { [weak self] in
                guard let self else { return }
                // Stopped before it ran, or refused at the tap's own guard: give the claimed day back.
                if await self.tap(target, auto: true) == nil { self.plugin.autoTapAborted(model) }
            }
        case .held(let reason):
            reportNotShown(reason: reason, variant: shown.variant, fields: shown.presentation.eventFields)
            // Present again without the auto tap: the same look, now only tapped by the user.
            reevaluate()
        }
    }

    /// Arms the auto tap the gate found (at willEnterForeground, before the app is active): it fires
    /// on didBecomeActive, and is cancelled on didEnterBackground (the next foreground's gate arms it
    /// again). Removed when it fires, is cancelled, or the view goes.
    private func waitUntilActive() {
        guard activeObservers.isEmpty else { return }
        let center = NotificationCenter.default
        activeObservers = [
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainDelivery.run {
                    guard let self else { return }
                    self.stopWaitingUntilActive()
                    self.fireAutoTapIfNeeded()
                }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainDelivery.run { self?.stopWaitingUntilActive() }
            },
        ]
    }

    private func stopWaitingUntilActive() {
        activeObservers.forEach(NotificationCenter.default.removeObserver)
        activeObservers = []
    }

    private func scheduleRefreshAt() {
        refreshAtTask?.cancel()
        guard let at = shown?.presentation.refreshAt else { return refreshAtTask = nil }
        let delay = max(0, at.timeIntervalSince(deps.now()))
        refreshAtTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(min(delay, 7 * 86_400) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.reevaluate()
        }
    }

    private func scheduleRegate() {
        regateTask?.cancel()
        guard let at = shown?.presentation.regateAt else { return regateTask = nil }
        let delay = max(0, at.timeIntervalSince(deps.now()))
        regateTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(min(delay, 7 * 86_400) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    /// Marks the shown item stale when its held offers expire. No request: whoever can see or tap
    /// it next (an appear, a foreground, a tap) runs the gate.
    private func scheduleStale() {
        staleTask?.cancel()
        // While a container is up beside the slot's own look (mode 4), its held set expires too.
        let container = escalation == .showing ? containerShown?.presentation.staleAt : nil
        guard let at = [shown?.presentation.staleAt, container].compactMap({ $0 }).min() else { return staleTask = nil }
        let delay = max(0, at.timeIntervalSince(deps.now()))
        staleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(min(delay, 7 * 86_400) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.isStale = true
        }
    }

    // MARK: - Actions

    /// Hides the shown item on this device for good. No server write.
    func dismiss() {
        // Like a second tap, a dismiss waits for the tap action in flight.
        guard !isActing, let shown, shown.presentation.dismissible else { return }
        dismissals.add(shown.presentation.contentKey, now: deps.now())
        for key in shown.presentation.dismissAlso { dismissals.add(key, now: deps.now()) }
        deps.track(.dismissed(eventContext(for: shown)))
        // Every mounted host of this trigger, this one included, presents again.
        NotificationCenter.default.post(name: .encoreTriggerDismissed, object: nil, userInfo: ["trigger": Plugin.dismissalTrigger])
    }

    /// The offer set behind the shown item may no longer be what a tap would open: block taps
    /// at once, then run the gate again (the variant stays cached).
    func heldOffersChanged() {
        // Turned off: a container goes now, even for a view that went away.
        if deps.identity() == nil { turnedOff() }
        regatePending = true
        // Off screen: taps stay blocked, and the next appearance's gate lifts it.
        guard hasAppeared, !isStopped else { return }
        heldRegate?.cancel()
        heldRegate = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    /// A notification asks for a fresh gate (foreground, configure, a user change). A host whose
    /// view went away waits for its next appearance instead.
    func notifiedRefresh() {
        guard hasAppeared, !isStopped else { return }
        Task { [weak self] in await self?.refresh() }
    }

    /// The view appeared (again): notifications may refresh it from here on.
    func start() {
        if isStopped || !hasAppeared {
            loadingSince = deps.now()
            drawnAt = shown == nil ? nil : deps.now()
        }
        hasAppeared = true
        isStopped = false
    }

    /// The view went away: drop refreshes in flight, stop the auto tap and the timers. Until its
    /// next appearance (``start()``), notifications do not load it again.
    func stop() {
        isStopped = true
        generation += 1
        momentTask?.cancel()
        momentTask = nil
        autoTapTask?.cancel()
        autoTapTask = nil
        stopWaitingUntilActive()
        // Taps stay blocked: the next appearance's gate is the one that lifts it.
        heldRegate?.cancel()
        heldRegate = nil
        refreshAtTask?.cancel()
        refreshAtTask = nil
        regateTask?.cancel()
        regateTask = nil
        staleTask?.cancel()
        staleTask = nil
        visibilityChanged(false)
    }

    // MARK: - Presented looks

    /// The container's look draws its companion in the slot while it is up (`slot.whilePresented: inline`).
    private var companionWhilePresented: Bool {
        containerShown?.presentation.presented?.slot.whilePresented == .inline
    }

    /// `whilePresented` while the container is up, `afterClose` on whatever the post-close re-ask draws:
    /// stamped on an inline look a slot rule drew in this mount. Nil before any presented look, and
    /// for the inline fallback after a held limit (the popup never showed).
    private var slotPhase: String? {
        switch escalation {
        case .showing: return "whilePresented"
        case .ended: return containerClosed ? "afterClose" : nil
        case .idle, .waiting, .delaying: return nil
        }
    }

    /// The presented look on show, once: the device limits a slot's visibility cannot change, then a
    /// wait for the slot to be half visible and uncovered with the app active, then its delay, then
    /// every limit again (the first session's included), then the container.
    func escalateIfNeeded() {
        guard let shown, let presented = shown.presentation.presented, !suppressed, !isStopped else { return }
        // A look on show is never 0 pt (its root height is checked above 0, and one that fails is never
        // shown): this is the gifts spot asking again. The answer that follows escalates on its own.
        guard shown.presentation.height > 0 else { return }
        if escalation == .idle {
            // The first session's quiet period is judged when the slot is seen, not when the answer lands.
            if let limit = deps.limits().check(
                placement: placement, caps: .init(presented), now: deps.now(), foreground: true, sheetUp: false, firstSession: false
            ) {
                return hold(limit, shown: shown)
            }
            escalation = .waiting
        }
        guard escalation == .waiting else { return }
        if !presentsWithoutSlot {
            // Not seen yet, or the app away: wait with no event (Android waits the same way). The next
            // visibility change or foreground calls back here.
            guard isVisible, deps.isActive() else { return }
            // Covered (the app's own modal): the probe reports no change when a cover goes, so check again.
            guard visibilityCheck?() ?? true else { return pollUncovered() }
        }
        escalation = .delaying
        escalationTask?.cancel()
        let key = shown.presentation.contentKey
        let delay = UInt64(presented.delayMs) * 1_000_000
        escalationTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled, let self, self.escalation == .delaying else { return }
            guard self.shown?.presentation.contentKey == key else { return self.waitLapsed() }
            self.showContainer()
        }
    }

    /// The look on show changed during the wait: wait afresh for the one on show now, or, with none
    /// to present, end (a slotless host answers that nothing could show).
    private func waitLapsed() {
        escalationTask = nil
        guard shown?.presentation.presented != nil, shown?.presentation.height ?? 0 > 0 else {
            escalation = .idle
            guard presentsWithoutSlot else { return }
            onContainerHeld?(nil)
            return endWithoutSlot()
        }
        escalation = .waiting
        escalateIfNeeded()
    }

    /// While the slot is in view but covered, looks again every quarter second.
    private func pollUncovered() {
        guard escalationTask == nil else { return }
        escalationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self, self.escalation == .waiting else { return }
            self.escalationTask = nil
            self.escalateIfNeeded()
        }
    }

    /// The wait ended: every limit, live, then the container.
    private func showContainer() {
        escalationTask = nil
        // Turned off, or another user, during the wait: never the container (nor its caps).
        guard let identity = deps.identity() else { return turnedOff() }
        guard identity == loadedIdentity else {
            clear()
            return waitLapsed()
        }
        guard let shown, let presented = shown.presentation.presented else { return waitLapsed() }
        // Covered meanwhile (the app's own modal): never over it; wait for it to go.
        if !presentsWithoutSlot, !(visibilityCheck?() ?? true) {
            escalation = .waiting
            return pollUncovered()
        }
        let caps = TriggerPresentationLimits.Caps(presented)
        if let limit = deps.limits().check(placement: placement, caps: caps, now: deps.now(), foreground: deps.isActive(), sheetUp: deps.sheetUp()) {
            // The app away or a sheet up clears by itself: a slot waits it out (no event); the claim
            // handle, with no slot to wait in, answers at once.
            guard limit.isTransient, !presentsWithoutSlot else { return hold(limit, shown: shown) }
            escalation = .waiting
            return pollUncovered()
        }
        let container = TriggerContainer(mode: presented.mode, view: containerView(mode: presented.mode)) { [weak self] in
            self?.containerRemoved()
        }
        guard deps.presentContainer(container) else {
            escalation = .ended
            onContainerHeld?(nil)
            return fallBackInline(after: nil)
        }
        escalation = .showing
        containerShown = shown
        containerImpressed = false
        containerClosed = false
        deps.limits().recordShown(placement: placement, now: deps.now())
        onContainerShown?(presented.mode)
        // Mode 4: the slot asks for its inline look now and draws the companion under the container.
        if presented.slot.whilePresented == .inline, !presentsWithoutSlot {
            presentations = .inlineOnly
            Task { [weak self] in await self?.refresh() }
        }
        // Its impression counts once it has been on screen for the dwell, as a slot's does (a tap or a close counts it first; a sheet that takes the screen sooner, none).
        let dwell = deps.viewDwellNanoseconds
        escalationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: dwell)
            guard !Task.isCancelled, let self, self.escalation == .showing else { return }
            self.containerImpression()
        }
    }

    /// The container's impression, once. Its own exposure: the inline look the slot draws afterwards counts its own.
    private var containerImpressed = false
    private func containerImpression() {
        guard !containerImpressed, let shown = containerShown else { return }
        containerImpressed = true
        countImpression(shown)
    }

    /// The impression event, then the plug-in's tally. The slot phase it carried is kept for the click or
    /// dismissal of the same exposure. `appearance`: a slot look's, sent once per appearance across every
    /// mount (a rebuild sends nothing more) and told to the plug-in once per mount; nil (the container's own
    /// episode) always sends.
    private func countImpression(_ shown: Shown, appearance: TriggerAppearances.Key? = nil) {
        var context = eventContext(for: shown)
        if let appearance {
            if let counted = deps.appearances().count(appearance) {
                context.fields.triggerSessionId = counted.sessionId
                context.fields.appearanceSeq = counted.sequence
                deps.track(.impression(context))
            } else {
                #if DEBUG
                EncoreDebugTrace.record("impression.sameAppearance", ["trigger": Plugin.id, "placement": placement])
                #endif
            }
            if tallied.insert("\(shown.variant.step ?? "")|\(appearance.contentKey)").inserted {
                plugin.impressed(shown.presentation.model, variant: shown.variant, placement: placement, now: deps.now())
            }
        } else {
            deps.track(.impression(context))
            plugin.impressed(shown.presentation.model, variant: shown.variant, placement: placement, now: deps.now())
        }
        if exposures.count >= keptExposures {
            // The looks on screen keep theirs: a click or dismissal still names the impression it follows.
            let onScreen = Set([self.shown, containerShown].compactMap { $0.map(Self.exposureKey) })
            exposures = exposures.filter { onScreen.contains($0.key) }
        }
        exposures[Self.exposureKey(shown)] = Exposure(slotPhase: context.fields.slotPhase)
    }

    /// The motion clock key of a drawn content: the container's copy of a look is its own content.
    static func motionKey(_ shown: Shown) -> String { exposureKey(shown) }

    /// A presented look and the inline look drawn after it share a content key: told apart here.
    private static func exposureKey(_ shown: Shown) -> String {
        shown.presentation.presented == nil ? shown.presentation.contentKey : shown.presentation.contentKey + "|presented"
    }

    /// A limit held the presented look back: reported, then the slot asks for its inline look.
    private func hold(_ limit: TriggerPresentationLimit, shown: Shown) {
        escalation = .ended
        var fields = shown.presentation.eventFields
        fields.presentation = shown.presentation.presented?.mode.rawValue
        fields.presentationLimit = limit.rawValue
        reportNotShown(reason: TriggerWire.NotShownReason.presentationLimited, variant: shown.variant, fields: fields)
        onContainerHeld?(limit)
        // The popup never showed, so this is not its close: the slot asks inline whatever `afterClose` says.
        fallBackInline(after: nil)
    }

    /// The user tapped the look in its container: it closes, and the tap opens the sheet as an inline tap does.
    func containerTapped(_ target: String) {
        guard escalation == .showing, let shown = containerShown else { return }
        // Locked: the look hints in place and the container stays.
        if plugin.isHostLocked(shown.presentation.model) {
            Task { [weak self] in await self?.tap(target, on: shown) }
            return
        }
        escalation = .ended
        containerClosed = true
        endEscalation(closing: false)
        // A click is never without its impression.
        containerImpression()
        deps.limits().recordTap(placement: placement, now: deps.now())
        deps.closeContainer()
        let presentedKey = shown.presentation.contentKey
        // Closing the slot clears the stale mark; the tap still owes the expired set its fresh gate.
        let stale = isStale
        let epoch = identityEpoch
        // An expired set's fresh gate asks for the popup's own look (mode 4 included), so its offers open
        // whether or not there is a companion; the inline re-ask waits for the tap.
        if !presentsWithoutSlot {
            if shown.presentation.presented?.slot.afterClose == .hidden { closeSlot() } else { presentations = stale ? .mount : .inlineOnly }
        }
        Task { [weak self] in
            guard let self else { return }
            await self.tap(target, on: shown, stale: stale)
            if self.presentsWithoutSlot { return self.endWithoutSlot() }
            if self.slotClosed { return self.clear() }
            // A user change meanwhile asks with every mode for the new user.
            guard self.identityEpoch == epoch else { return }
            self.presentations = .inlineOnly
            // Still the popup's look (no refresh since, or a stale tap's gate drew it): ask for the inline one.
            if self.shown?.presentation.presented != nil, self.shown?.presentation.contentKey == presentedKey {
                await self.refresh()
            }
        }
    }

    /// The X, a swipe or the escape gesture closed the container.
    func containerDismissed() {
        guard escalation == .showing else { return }
        escalation = .ended
        containerClosed = true
        endEscalation(closing: false)
        // The container's look is the one dismissed, whatever the slot draws meanwhile.
        let presented = containerShown?.presentation.presented
        if let shown = containerShown, let presented {
            deps.limits().recordDismiss(placement: placement, caps: .init(presented), now: deps.now())
            // The user saw it, however briefly: a dismissal is never without its impression.
            containerImpression()
            deps.track(.dismissed(eventContext(for: shown)))
        }
        deps.closeContainer()
        fallBackInline(after: presented)
    }

    /// Something else took the screen (a sheet): the container is gone, with no event.
    private func containerRemoved() {
        guard escalation == .showing else { return }
        escalation = .ended
        containerClosed = true
        endEscalation(closing: false)
        fallBackInline(after: containerShown?.presentation.presented)
    }

    /// From now on this mount asks for its inline look (cached for the session) and draws that answer,
    /// unless the container that just closed had `slot.afterClose: hidden`: then the slot stays empty for the
    /// app session. `presented` is nil when no container closed (a held limit, no screen): the re-ask runs.
    private func fallBackInline(after presented: TriggerPresented?) {
        guard !presentsWithoutSlot else { return endWithoutSlot() }
        if presented?.slot.afterClose == .hidden { return closeSlot() }
        presentations = .inlineOnly
        Task { [weak self] in await self?.refresh() }
    }

    /// `slot.afterClose: hidden`: the placement's slot draws nothing and asks nothing for the rest of the app
    /// session, a fetch in flight included (the generation moves on).
    private func closeSlot() {
        deps.limits().closeSlot(placement: placement, userId: deps.identity()?.userId)
        generation += 1
        clear()
    }

    /// A slotless host has nothing to draw afterwards: it stops (no notification loads it again).
    private func endWithoutSlot() {
        stop()
        onContainerEnded?()
        onContainerEnded = nil
    }

    /// Stops a wait in flight; `closing` also takes a showing container down.
    private func endEscalation(closing: Bool) {
        escalationTask?.cancel()
        escalationTask = nil
        if closing { deps.closeContainer() }
    }

    /// The container's view: the look as the slot would draw it, inside the mode's chrome.
    private func containerView(mode: TriggerPresentationMode) -> AnyView {
        if #available(iOS 17.0, *) {
            return AnyView(TriggerPresentedLook(model: self, mode: mode))
        }
        return AnyView(EmptyView())
    }

    /// Reports the click and runs the plug-in's action. One action at a time. A user's click
    /// goes out first; an auto tap that opens a sheet is reported only once that sheet shows.
    /// Returns what ``onResult`` got, `.noOffers` when an expired set's fresh gate found none, or nil
    /// when nothing was handed to it.
    @discardableResult
    func tap(_ target: String, auto: Bool = false) async -> PresentationResult? {
        await tap(target, auto: auto, on: nil)
    }

    /// `on`: the container's look, when the slot draws another beside it; nil acts on the look on show.
    /// `stale`: whether its held offers had expired, when the caller cleared the mark first.
    @discardableResult
    private func tap(_ target: String, auto: Bool = false, on container: Shown?, stale: Bool? = nil) async -> PresentationResult? {
        // Locked, whatever the look says: no sheet and no event (it opened nothing), only a hint.
        if let shown = container ?? shown, plugin.isHostLocked(shown.presentation.model) {
            if !auto { hint() }
            return nil
        }
        // The held offers expired: the tap waits for a fresh gate, then acts on what it shows.
        let regated = (stale ?? isStale) && !auto && !isActing && !regatePending
        let regateEpoch = identityEpoch
        if regated {
            isActing = true
            await refresh(forTap: true)
            isActing = false
        }
        // A user change during that gate: this tap was the old user's, so it never opens the new user's offers.
        guard !regated || identityEpoch == regateEpoch else { return nil }
        // After that gate, the fresh look: the container's frozen one holds the expired set.
        guard !isActing, !regatePending, let shown = (regated ? nil : container) ?? shown else {
            // Only that gate answering nothing can say there are no offers. Anything else opened nothing.
            return regated && shown == nil && gateFoundNothing ? .notPresented(.noOffers) : nil
        }
        // A slot closed for the session draws nothing of that gate's answer: the tap acts on it unseen.
        if regated, slotClosed { clear() }
        #if DEBUG
        EncoreDebugTrace.record("tap", ["trigger": Plugin.id, "placement": placement, "target": target])
        #endif
        let presentationId = plugin.opensSheet(shown.presentation.model, target: target) ? UUID().uuidString : nil
        // The click names the look the user tapped (the popup, after its fresh gate too); a look's own
        // pop is its own event (no target).
        let tapped = container ?? shown
        let clicked = auto
            ? TriggerEvent.autoOpened(eventContext(for: tapped), presentationId: presentationId)
            : TriggerEvent.clicked(eventContext(for: tapped), target: target, presentationId: presentationId)
        var showingObserver: NSObjectProtocol?
        if auto, let presentationId {
            let track = deps.track
            showingObserver = NotificationCenter.default.addObserver(forName: .encoreSheetShowingDidChange, object: nil, queue: nil) { note in
                guard note.userInfo?["presentationId"] as? String == presentationId else { return }
                MainDelivery.run { track(clicked) }
            }
        } else {
            deps.track(clicked)
        }
        defer { showingObserver.map(NotificationCenter.default.removeObserver) }
        isActing = true
        let epoch = identityEpoch
        // Retries of one presentation (a pop waiting behind another sheet) are one sheet: keep the last result.
        let sheetResult = TriggerSheetResultBox()
        let context = TriggerTapContext(
            placement: placement,
            settings: settings,
            appearance: appearance,
            variant: shown.variant,
            presentationId: presentationId,
            presentSheet: { [weak self, presentSheet = deps.presentSheet] request in
                var request = request
                if request.publisherReward == nil { request.publisherReward = self?.publisherReward }
                request.sheetText = self?.sheetText ?? TriggerSheetText()
                request.appearance = self?.appearance
                request.cancelsWithTask = auto
                request.moment = self?.moment
                request.component = EncoreComponent(triggerId: Plugin.id)
                let result = await presentSheet(request, presentationId)
                sheetResult.value = result
                return result
            },
            isCurrent: { [weak self] in self?.identityEpoch == epoch && !Task.isCancelled },
            isSameIdentity: { [weak self] in self.map { $0.identityEpoch == epoch } ?? true },
            now: deps.now()
        )
        let outcome = await plugin.onTap(shown.presentation.model, target: target, context: context)
        // An automatic open aborted before it showed (its view went away) opened nothing to report.
        var reported: PresentationResult?
        if let result = sheetResult.value, result != .notPresented(.error(OfferSheetCoordinator.cancelledByCaller)) {
            reported = result
            onResult?(result)
        }
        // A user change meanwhile already released the guard; this result is not the new user's.
        guard epoch == identityEpoch else { return reported }
        isActing = false
        if outcome == .refresh { await refresh() } else { fireAutoTapIfNeeded() }
        return reported
    }

    /// The engine's `hint` state for a while; never while a tap is in flight.
    private func hint() {
        guard !isActing else { return }
        hintTask?.cancel()
        isHinting = true
        let duration = deps.hintNanoseconds
        hintTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: duration)
            guard !Task.isCancelled else { return }
            self?.isHinting = false
        }
    }

    private func endHint() {
        hintTask?.cancel()
        hintTask = nil
        if isHinting { isHinting = false }
    }

    // MARK: - Viewed

    /// The view crossed the half-visible line (geometry; covers are checked apart). `impression` fires after a full dwell.
    func visibilityChanged(_ visible: Bool) {
        visibilityChanged(visible, covered: false)
    }

    /// `covered`: an Encore sheet or another modal is over it, as its view measured; it ends the appearance.
    func visibilityChanged(_ visible: Bool, covered: Bool) {
        isVisible = visible
        isCovered = covered
        syncAppearance()
        if visible {
            escalateIfNeeded()
        } else if escalation == .delaying {
            // The slot left during the wait: it starts over when the slot is seen again.
            escalationTask?.cancel()
            escalationTask = nil
            escalation = .waiting
        }
        // A fresh report starts over: stop waiting and check from now.
        if waitingUncovered {
            waitingUncovered = false
            dwellTask?.cancel()
            dwellTask = nil
        }
        if visible {
            startDwellIfNeeded()
        } else {
            cancelDwell()
        }
    }

    private func cancelDwell() {
        dwellTask?.cancel()
        dwellTask = nil
        waitingUncovered = false
    }

    /// While the trigger stays in view but covered, checks again every quarter second.
    private func waitUntilUncovered() {
        #if DEBUG
        EncoreDebugTrace.record("impression.covered", ["trigger": Plugin.id, "placement": placement])
        #endif
        waitingUncovered = true
        dwellTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self, self.isVisible else { return }
                if self.uncoveredNow() {
                    self.dwellTask = nil
                    self.waitingUncovered = false
                    return self.startDwellIfNeeded()
                }
            }
        }
    }

    /// The once record of a holdout exposure: once per mount (and user), as on every platform.
    private var holdoutKey: String { "holdout" }

    /// What the dwell would count now: the drawn look's content key, or a pending holdout's; nil for nothing.
    private var exposureToTime: String? {
        if let shown {
            // Nothing drawn (zero height) is never viewed; nor is a look under an Encore sheet (its appearance waits).
            guard shown.presentation.slotHeight > 0, !isSheetShowing,
                  !viewed.contains(shown.presentation.contentKey) else { return nil }
            return shown.presentation.contentKey
        }
        guard pendingHoldout != nil, !viewed.contains(holdoutKey) else { return nil }
        return holdoutKey
    }

    /// The live cover check, or the last measured cover without a probe. Seen live clears a measured cover
    /// that went with no signal (the app's own modal), so the look's next appearance starts.
    private func uncoveredNow() -> Bool {
        guard let check = visibilityCheck else { return !isCovered }
        let seen = check()
        if seen, isCovered {
            isCovered = false
            syncAppearance()
        }
        return seen
    }

    private func startDwellIfNeeded() {
        // Nothing while the app is not active (background, Control Center, a call banner): becoming active starts it.
        guard !suppressed, dwellTask == nil, deps.isActive(), let key = exposureToTime else { return }
        // Covered already (a sheet or modal over it): wait for it to go before timing.
        guard uncoveredNow() else { return waitUntilUncovered() }
        let dwell = deps.viewDwellNanoseconds
        #if DEBUG
        EncoreDebugTrace.record("impression.dwellStart", ["trigger": Plugin.id, "placement": placement])
        #endif
        dwellTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: dwell)
            guard !Task.isCancelled else { return }
            self?.dwellElapsed(for: key)
        }
    }

    private func dwellElapsed(for key: String) {
        dwellTask = nil
        guard isVisible, deps.isActive(), exposureToTime == key else { return }
        // A sheet or modal may have covered it during the dwell without moving it. A host's
        // own modal sends no signal when it goes, so keep checking, then dwell afresh.
        guard uncoveredNow() else { return waitUntilUncovered() }
        guard viewed.insert(key).inserted else { return }
        #if DEBUG
        EncoreDebugTrace.record("impression.fired", ["trigger": Plugin.id, "placement": placement, "key": key])
        #endif
        guard let shown else { return holdoutExposed() }
        syncAppearance()
        countImpression(shown, appearance: appearanceKey(key))
        // An auto tap waits for this impression.
        fireAutoTapIfNeeded()
    }

    /// The held-out user would have seen the component now: the holdout's `eligible_not_shown`.
    private func holdoutExposed() {
        guard let holdout = pendingHoldout else { return }
        pendingHoldout = nil
        awaitsHoldoutExposure = false
        var fields = TriggerEventFields()
        fields.dayIndex = holdout.dayIndex
        sendNotShown(reason: TriggerWire.NotShownReason.holdout, variant: holdout, fields: fields)
    }

    /// A look this SDK cannot draw: logged once per variant, and reported as Android does, with the
    /// served layout and the variant's ids and no item fields.
    private func reportUnrenderable(_ failure: TriggerUnrenderable, variant: TriggerVariant, layout: String?) {
        TriggerLog.once("\(Plugin.id).unrenderable.\(variant.variantId ?? "nil").\(layout ?? "-")",
                        "\(Plugin.id) variant \(variant.variantId ?? "nil") is unrenderable at \(failure.path): \(failure.detail); rendering nothing")
        reportNotShown(reason: TriggerWire.NotShownReason.unrenderable, variant: variant, fields: TriggerEventFields(layout: layout))
    }

    /// Reports that the trigger would have rendered but did not, once per (trigger,
    /// placement, reason) per local day on this device.
    private func reportNotShown(reason: String, variant: TriggerVariant?, fields: TriggerEventFields) {
        // A host hidden inside a slot was never the one the user reached.
        guard !suppressed else { return }
        let parts = deps.calendar.dateComponents([.year, .month, .day], from: deps.now())
        let day = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        let key = TriggerNotShownRecords.key(trigger: Plugin.id, placement: PlacementLabel.sanitized(placement) ?? "", reason: reason)
        guard (deps.storage.load(key) as String?) != day else { return }
        deps.storage.save(day, to: key)
        sendNotShown(reason: reason, variant: variant, fields: fields)
    }

    /// A behavior's hide after a completion (`after_complete_hide`): once per completion per
    /// (trigger, placement), keyed on the completion, never on the day.
    private func reportHidden(variant: TriggerVariant, completion: String?) {
        guard !suppressed else { return }
        let reason = TriggerWire.NotShownReason.afterCompleteHide
        let key = TriggerNotShownRecords.key(trigger: Plugin.id, placement: PlacementLabel.sanitized(placement) ?? "", reason: reason)
        // Only a completion is marked: a later empty read with none marks nothing.
        guard let completion else { return }
        guard (deps.storage.load(key) as String?) != completion else { return }
        deps.storage.save(completion, to: key)
        // The response's variant when it names one (as Android sends it); nil otherwise.
        sendNotShown(reason: reason, variant: TriggerVariant(
            variantId: variant.variantId, experimentId: variant.experimentId, locale: variant.locale,
            step: variant.step, stepExperimentId: variant.stepExperimentId
        ), fields: TriggerEventFields())
    }

    private func sendNotShown(reason: String, variant: TriggerVariant?, fields: TriggerEventFields) {
        var context = TriggerEventContext(
            trigger: Plugin.id,
            useCase: settings.useCase,
            placementId: PlacementLabel.sanitized(placement),
            variantId: variant?.variantId,
            experimentId: variant?.experimentId,
            fields: fields,
            servedLocale: variant?.locale,
            hostTrigger: TriggerEventContext.hostTrigger(of: Plugin.id, settings: settings)
        )
        context.step = variant?.step
        context.stepExperimentId = variant?.stepExperimentId
        // The look read decides (a reminder in the spot carries none); a foreign look is never the mount's
        // own; before any look, the report is the mount's own.
        let carries: Bool
        switch config {
        case .config(_, let read)?: carries = plugin.carriesHostState(config: read)
        case .foreign?: carries = false
        default: carries = plugin.carriesHostState(config: nil)
        }
        if carries { context.hostStatus = hostState?.status.rawValue }
        deps.track(.eligibleNotShown(context, reason: reason))
    }

    /// The look drawn names the event; a look drawn in another trigger's spot names that spot as its host.
    private func eventContext(for shown: Shown) -> TriggerEventContext {
        let drawn = shown.variant.drawnTrigger
        var fields = shown.presentation.eventFields
        fields.presentation = shown.presentation.presented?.mode.rawValue
        fields.dayIndex = shown.variant.dayIndex
        // A counted exposure's own phase; before it counts, the one its impression will have.
        if let counted = exposures[Self.exposureKey(shown)] {
            fields.slotPhase = counted.slotPhase
        } else if shown.presentation.presented == nil {
            fields.slotPhase = slotPhase
        }
        var context = TriggerEventContext(
            trigger: drawn ?? Plugin.id,
            useCase: settings.useCase,
            placementId: PlacementLabel.sanitized(placement),
            variantId: shown.variant.variantId,
            experimentId: shown.variant.experimentId,
            fields: fields,
            servedLocale: shown.variant.locale,
            hostTrigger: drawn != nil ? Plugin.id : TriggerEventContext.hostTrigger(of: Plugin.id, settings: settings)
        )
        context.step = shown.variant.step
        context.stepExperimentId = shown.variant.stepExperimentId
        if plugin.carriesHostState(shown.presentation.model) { context.hostStatus = hostState?.status.rawValue }
        return context
    }
}

/// Where a host is with its presented look.
internal enum TriggerEscalation: Equatable {
    /// Nothing checked yet.
    case idle
    /// Allowed so far; waiting for the slot to be seen.
    case waiting
    /// Waiting the look's delay.
    case delaying
    /// Its container is on screen.
    case showing
    /// Shown and closed, or held: the mount draws inline from here on.
    case ended
}

/// A presented look's container, for the overlay window.
internal struct TriggerContainer {
    let mode: TriggerPresentationMode
    let view: AnyView
    /// Something else took the screen (a sheet) and removed it.
    let onRemoved: @MainActor () -> Void
}

/// The last result of the sheet one tap action opened.
@MainActor
private final class TriggerSheetResultBox {
    var value: PresentationResult?
}

// MARK: - The sheet a trigger opens

extension TriggerSheetRequest {
    /// The placement a tap opens, exactly as the app's own `placement(_:).useCase(_:).show()` would,
    /// with the trigger's ``sheetAppearance`` as `.appearance(_:)`.
    @MainActor
    func placementBuilder(presentationId: String?) -> PlacementBuilder {
        var builder = Encore.shared.makePlacementBuilder(placement).useCase(useCase)
        if let presentationId { builder = builder.presentationId(presentationId) }
        if let sheetAppearance { builder = builder.appearance(sheetAppearance) }
        if let publisherReward { builder = builder.publisherReward(publisherReward) }
        if let headline = TriggerTextSlots.sanitized(sheetText.headline) { builder = builder.headline(headline) }
        if let subheadline = TriggerTextSlots.sanitized(sheetText.subheadline) { builder = builder.subheadline(subheadline) }
        if cancelsWithTask { builder = builder.cancellingWithTask() }
        if let moment { builder = builder.moment(moment) }
        // An auto pop opened itself: no tap, so no `initiation`.
        if let component { builder = builder.component(component, tapped: !cancelsWithTask) }
        return builder
    }

    /// The trigger's appearance as its sheet takes it: the accent and its ink only. A trigger's background
    /// and text are picked for a card, often over an image, so they never repaint the whole sheet.
    var sheetAppearance: AppearanceConfig? {
        guard let appearance, appearance.accentColor != nil else { return nil }
        var sheet = AppearanceConfig()
        sheet.accentColor = appearance.accentColor
        sheet.onAccentColor = appearance.onAccentColor
        return sheet
    }
}

// MARK: - Live Dependencies

extension TriggerHostModel.Dependencies {
    /// The configured SDK's client, user, analytics and sheet. Before `configure()`,
    /// there is no identity and every trigger renders nothing.
    @MainActor
    static var live: Self {
        Self(
            client: { Encore.shared.services?.oltpClient },
            sdkVersion: Encore.sdkVersion,
            identity: {
                // No identity while off, so every trigger draws nothing and requests nothing.
                guard Encore.shared.isEnabled, let user = Encore.shared.services?.user else { return nil }
                return TriggerIdentity(userId: user.currentUserId, language: user.language)
            },
            storage: UserDefaultsStore(),
            track: { $0.track(on: analyticsClient) },
            now: { Date() },
            presentSheet: { request, presentationId in await request.placementBuilder(presentationId: presentationId).show() },
            cache: .shared,
            calendar: .autoupdatingCurrent,
            isActive: { UIApplication.shared.applicationState == .active },
            isInBackground: { UIApplication.shared.applicationState == .background }
        )
    }
}

/// The eligible_not_shown "once" records: per (trigger, placement, reason), the day or the
/// completion last reported. ``Encore/reset()`` clears them with the claim log.
internal enum TriggerNotShownRecords {
    private static let prefix = "encore.trigger."
    private static let marker = ".not_shown."

    static func key(trigger: String, placement: String, reason: String) -> String {
        "\(prefix)\(trigger)\(marker)\(placement).\(reason)"
    }

    static func isRecord(_ key: String) -> Bool {
        key.hasPrefix(prefix) && key.contains(marker)
    }

    /// Removes every record in `defaults` (the live hosts' store).
    static func clear(in defaults: UserDefaults = StorageLocation.current.defaults) {
        for key in defaults.dictionaryRepresentation().keys where isRecord(key) {
            defaults.removeObject(forKey: key)
        }
    }
}
