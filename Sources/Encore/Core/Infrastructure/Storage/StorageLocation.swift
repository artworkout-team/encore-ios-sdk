// Where the SDK keeps its on-device state: UserDefaults and the user-domain Application Support and Caches
// folders. Every default store asks here, so an app always gets `system`, and the test bundle can give each
// parallel test process a copy of its own.

import Foundation

internal struct StorageLocation: @unchecked Sendable {
    let defaults: UserDefaults
    let applicationSupport: URL?
    let caches: URL?

    /// `UserDefaults.standard` and the system folders: what every app build uses.
    static let system = StorageLocation(
        defaults: .standard,
        applicationSupport: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
        caches: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    )

    /// Always `system` in an app. Only the test bundle sets it, once, before any test runs.
    nonisolated(unsafe) static var current = system
}
