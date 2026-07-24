import Foundation

enum RealtimeEndpoint {
    static func deriveWebSocketURL(
        baseURL: String,
        mode: ProviderEndpointMode = .production
    ) -> URL? {
        try? ProviderEndpoint.parse(baseURL, mode: mode).realtimeURL()
    }
}
