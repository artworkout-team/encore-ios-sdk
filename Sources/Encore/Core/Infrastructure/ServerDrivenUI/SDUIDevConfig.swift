//
//  SDUIDevConfig.swift  (source-distribution stub)
//
//  The dev-only SDUI variant subsystem (the real SDUIDevConfig + Variants/) is
//  internal testing tooling and is not shipped. `scripts/release/publish-source.sh`
//  swaps the real implementation for this no-op stub and drops `Variants/`, so the
//  variant JSON stays out of the public distribution while SDUIConfigurationManager's
//  `#if DEBUG` references (useDevConfig / devJSON / logStatus) still resolve.
//
//  Members here must mirror every SDUIDevConfig member the shipped sources reference
//  (SDUIConfigurationManager, the scene element's fixture hooks, OfferContext, OfferRowsModel, the mocks).
//

import Foundation

enum SDUIDevConfig {
    /// Never active in shipped builds — production always uses remote config → fallback.
    static var useDevConfig: Bool { false }
    static let mockVariantId: String? = nil
    static var devJSON: String { "{}" }
    static func logStatus() {}
    /// No fixture root: served scenes never resolve `fixture://`.
    static let fixtureRoot: URL? = nil
    static func fixtureURL(_ raw: String) -> URL? { URL(string: raw) }
    static let devRewardCopy: [String: String] = [:]
    static func fixtureOffersResponse(template: Data) -> Data? { nil }
    /// No dev rows variant: embedded offer rows always use the served reward template.
    static var devRowsTemplate: Data? { nil }
    static func launchArgumentValue(_ flag: String) -> String? { nil }
}
