import ActivityKit
import Foundation

@available(macOS 27.3, *)
struct QuotaActivityAttributes: ActivityAttributes {
    let providerID: String
    let providerName: String
    let metric: String
    let endsAt: Date

    struct ContentState: Codable, Hashable {
        let value: String
        let remaining: Double?
        let sampledAt: Date
        let resetsAt: Date?
        let unavailable: Bool
    }
}
