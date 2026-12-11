// A presentation that drew its 3D variant's `ui.fallback` (amendment 1): every event of it that carries
// `variant_id` (the variant that rendered) also names the variant intended, why, and at which stage.

import Foundation

internal enum PresentationSceneFallbacks {

    /// The scene fallback of one presentation.
    struct Record: Equatable {
        let intendedVariantId: String
        let reason: String
        let stage: String
    }

    private static let records = Atomic(PresentationMap<Record>())

    /// Records the fallback of `presentationId`; events before this carry none.
    static func register(_ record: Record, for presentationId: String) {
        records.mutate { $0[presentationId] = record }
    }

    static func record(for presentationId: String) -> Record? {
        records.value[presentationId]
    }

    /// The embedded rows' reason (D-10), which the backend takes on an embedded `sdk_offer_presented` only.
    static let notEmbeddable = "not_embeddable"

    /// Adds `intended_variant_id`, `scene_fallback_reason` and `stage` to an event of a fallen-back presentation
    /// that carries `variant_id`.
    static func stamp(_ properties: inout [String: Any], eventName: String? = nil) {
        guard properties["variant_id"] != nil, properties["intended_variant_id"] == nil,
              let presentationId = properties["presentation_id"] as? String,
              let record = records.value[presentationId] else { return }
        if record.reason == notEmbeddable,
           eventName != OfferPresentedEvent.eventName || properties["surface"] as? String != "embedded" { return }
        properties["intended_variant_id"] = record.intendedVariantId
        properties["scene_fallback_reason"] = record.reason
        properties["stage"] = record.stage
    }

    #if DEBUG
    static func resetForTesting() {
        records.value = PresentationMap()
    }
    #endif
}
