import Foundation

/// The one configuration every SDUI asset download starts from (images, animations, scene art), so a change to what
/// asset hosts receive lands once.
enum SDUIAssetSession {
    /// Asset hosts get no cookies or credentials from the host app. With a `cache`, responses are kept there under HTTP
    /// freshness; without one, nothing persists (an ephemeral session, for a loader that keeps its own cache).
    static func configuration(cache: URLCache?) -> URLSessionConfiguration {
        let configuration: URLSessionConfiguration = cache == nil ? .ephemeral : .default
        configuration.urlCache = cache
        configuration.requestCachePolicy = .useProtocolCachePolicy
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        return configuration
    }
}
