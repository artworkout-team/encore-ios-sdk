//
//  SDUIEvents.swift
//  Encore
//
//  Analytics events for Server-Driven UI tracking.
//  Includes config loading, state transitions, element interactions, and render performance.
//

import Foundation

// MARK: - Variant Context

/// Shared context stamped on every SDUI analytics event: the variant that
/// rendered the sheet plus the two dimensions the funnel is sliced by.
///
/// `useCase` and `placementId` are optional because the config-load event fires
/// outside any sheet — see `SDUIConfigLoadedEvent`. In-sheet events always carry
/// both.
struct SDUIVariantContext {
    let variantId: String?
    let useCase: UseCase?
    let placementId: String?

    init(variantId: String?, useCase: UseCase? = nil, placementId: String? = nil) {
        self.variantId = variantId
        self.useCase = useCase
        self.placementId = placementId
    }

    /// Empty context for when no variant is assigned (fallback)
    static let empty = SDUIVariantContext(variantId: nil)
}

// MARK: - Config Load Events

/// Tracked when SDUI config is successfully loaded
struct SDUIConfigLoadedEvent: AnalyticsEvent {
    static let eventName = "sdk_sdui_config_loaded"
    
    let variantId: String?
    /// "cache", "remote", "fallback". Frozen cross-SDK: a rung-2 render (the
    /// persisted variant/template pair) reports "cache", and a floor render
    /// reports "fallback" with a nil variant id.
    let loadSource: String
    let loadDurationMs: Double
    let presentationId: String?
    /// The use case this config was resolved for. `placement_id` is deliberately
    /// absent: a config load is identity-scoped (it also runs at `identify()`)
    /// and is deduped by content hash across placements, so no single placement
    /// owns it.
    let useCase: String?

    init(variant: SDUIVariantContext, loadSource: String, loadDurationMs: Double, presentationId: String? = nil) {
        self.variantId = variant.variantId
        self.loadSource = loadSource
        self.loadDurationMs = loadDurationMs
        self.presentationId = presentationId
        self.useCase = variant.useCase?.rawValue
    }
}

// MARK: - Scene Fallback

/// A 3D variant could not play, so the presentation drew its `ui.fallback` (`stage: presentation`), or a mounted
/// scene failed and held its last frame (`stage: mounted`). Once per presentation and stage.
struct SDUIVariantFallbackEvent: AnalyticsEvent {
    static let eventName = "sdk_sdui_variant_fallback"

    let intendedVariantId: String
    /// The variant that rendered: the fallback's id, or the 3D variant's own when a mounted scene held.
    let variantId: String?
    let experimentId: String?
    let sceneFallbackReason: String
    let stage: String
    let sceneId: String?
    let sceneLevel: Int?
    /// Milliseconds the art took to load before the decision; nil when no load was waited on.
    let loadMs: Int?
    let presentationId: String
    let useCase: String
    let placementId: String?
}

/// One play of a `scene` element, sent when it ends: completed, skipped, or a fallback with its reason and stage.
struct SceneSessionEvent: AnalyticsEvent {
    static let eventName = "sdk_scene_session"

    struct Frames: Encodable {
        let state: String
        let p95Ms: Double
        let maxMs: Double
        let over33: Int
        let pctOver167: Double

        private enum CodingKeys: String, CodingKey {
            case state, p95Ms = "p95_ms", maxMs = "max_ms", over33 = "over_33", pctOver167 = "pct_over_16_7"
        }
    }

    let sceneId: String
    let sceneLevel: Int
    let renderer: String
    let tier: String
    let outcome: String
    let sceneFallbackReason: String?
    let stage: String?
    let furthestState: String
    let loadMs: Int
    let frames: [Frames]
    let presentationId: String
    let variantId: String?
    let experimentId: String?
    let useCase: String
    let placementId: String?
    /// Amendment 5: each hosted font this presentation drew in the fallback face, by id. Absent when every one drew.
    let fontMisses: [FontMiss]?

    struct FontMiss: Encodable, Equatable {
        let id: String
        let reason: String
    }

    static let maxFontMisses = 8

    init(_ summary: SceneSessionSummary, presentationId: String, variantId: String?, experimentId: String?,
         useCase: String, placementId: String?, fontMisses: [String: SDUIAssetFontMiss]? = nil) {
        let misses = (fontMisses ?? [:]).sorted { $0.key < $1.key }.prefix(Self.maxFontMisses)
        self.fontMisses = misses.isEmpty ? nil : misses.map { FontMiss(id: $0.key, reason: $0.value.rawValue) }
        sceneId = summary.sceneId
        sceneLevel = summary.sceneLevel
        renderer = "scenekit"
        tier = summary.tier
        outcome = summary.outcome
        sceneFallbackReason = summary.fallbackReason
        stage = summary.stage
        furthestState = summary.furthestState
        loadMs = summary.loadMs
        frames = summary.frames.map { Frames(state: $0.state, p95Ms: $0.p95Ms, maxMs: $0.maxMs, over33: $0.over33, pctOver167: $0.pctOver16_7) }
        self.presentationId = presentationId
        self.variantId = variantId
        self.experimentId = experimentId
        self.useCase = useCase
        self.placementId = placementId
    }
}

// MARK: - State Transition Events

/// Tracked when state machine transitions between states
struct SDUIStateTransitionEvent: AnalyticsEvent {
    static let eventName = "sdk_sdui_state_transition"
    
    let variantId: String?
    let fromState: String
    let toState: String
    let presentationId: String
    let timeInPreviousStateMs: Double
    let useCase: String?
    let placementId: String?

    init(variant: SDUIVariantContext, fromState: String, toState: String, presentationId: String, timeInPreviousStateMs: Double) {
        self.variantId = variant.variantId
        self.fromState = fromState
        self.toState = toState
        self.presentationId = presentationId
        self.timeInPreviousStateMs = timeInPreviousStateMs
        self.useCase = variant.useCase?.rawValue
        self.placementId = variant.placementId
    }
}

/// Tracked when a value is set in the state machine
struct SDUIValueSetEvent: AnalyticsEvent {
    static let eventName = "sdk_sdui_value_set"
    
    let variantId: String?
    let key: String
    let value: String
    let presentationId: String
    let useCase: String?
    let placementId: String?

    init(variant: SDUIVariantContext, key: String, value: String, presentationId: String) {
        self.variantId = variant.variantId
        self.key = key
        self.value = value
        self.presentationId = presentationId
        self.useCase = variant.useCase?.rawValue
        self.placementId = variant.placementId
    }
}

// MARK: - Element Interaction Events

/// Tracked when any SDUI button is tapped
struct SDUIButtonTappedEvent: AnalyticsEvent {
    static let eventName = "sdk_sdui_button_tapped"
    
    let variantId: String?
    let actionType: String       // "close", "claimOffer", "setState", "setValue", "openUrl"
    let presentationId: String
    let currentState: String
    let useCase: String?
    let placementId: String?
    /// The tapped node's served `elementId`; absent when the template carries none.
    let elementId: String?
    /// The offer of the card the control sits on, inside an `offers` forEach item only.
    let campaignId: String?
    /// The item's category, inside a `categories` forEach item only.
    let categoryName: String?
    /// `embedded` when the tap was in offer rows; omitted for the sheet.
    let surface: String?

    init(
        variant: SDUIVariantContext, actionType: String, presentationId: String, currentState: String,
        elementId: String? = nil, campaignId: String? = nil, categoryName: String? = nil, surface: String? = nil
    ) {
        self.surface = surface
        self.elementId = elementId
        self.campaignId = campaignId
        self.categoryName = categoryName
        self.variantId = variant.variantId
        self.actionType = actionType
        self.presentationId = presentationId
        self.currentState = currentState
        self.useCase = variant.useCase?.rawValue
        self.placementId = variant.placementId
    }
}

/// One user scroll coming to rest in a served scroll view.
struct SDUIScrollSettle: Encodable, Equatable {
    let elementId: String
    let axis: String
    /// Points from the content's leading edge to the visible area's leading edge.
    let offsetPt: Double
    /// The centred offer, on horizontal offer carousels only.
    let campaignId: String?
    /// Milliseconds since `sdk_offer_presentation_success`.
    let tMs: Int
}

/// The settles a sheet collected since the last send, sent on close or background (EncoreKit/backend#848).
struct SDUIScrollSummaryEvent: AnalyticsEvent {
    static let eventName = "sdk_sdui_scroll_summary"

    static let maxSettles = 100

    let variantId: String?
    let presentationId: String
    let useCase: String?
    let placementId: String?
    let settles: [SDUIScrollSettle]
    let truncated: Bool

    init(variant: SDUIVariantContext, presentationId: String, settles: [SDUIScrollSettle], truncated: Bool) {
        self.variantId = variant.variantId
        self.presentationId = presentationId
        self.useCase = variant.useCase?.rawValue
        self.placementId = variant.placementId
        self.settles = settles
        self.truncated = truncated
    }
}

/// Tracked when user scrolls in an SDUI scroll view
struct SDUIScrollEvent: AnalyticsEvent {
    static let eventName = "sdk_sdui_scroll"
    
    let variantId: String?
    let scrollAxis: String       // "horizontal", "vertical"
    let scrollPosition: Int      // page/item index
    let presentationId: String
    let useCase: String?
    let placementId: String?

    init(variant: SDUIVariantContext, scrollAxis: String, scrollPosition: Int, presentationId: String) {
        self.variantId = variant.variantId
        self.scrollAxis = scrollAxis
        self.scrollPosition = scrollPosition
        self.presentationId = presentationId
        self.useCase = variant.useCase?.rawValue
        self.placementId = variant.placementId
    }
}

// MARK: - Render Performance Events
