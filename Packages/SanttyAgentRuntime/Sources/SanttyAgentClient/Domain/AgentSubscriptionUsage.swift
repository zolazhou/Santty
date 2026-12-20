import Foundation

/// A connection's current account limits. Never part of a persisted thread.
public struct AgentSubscriptionUsage: Codable, Equatable, Sendable {
    public struct Window: Codable, Equatable, Sendable {
        public let pool: String
        public let label: String
        public let usedPercent: Double
        public let resetsAt: Date?
        let minutes: Int?
        let model: String?
        let id: String

        public init?(_ id: String, pool: String, label: String?, percent: Double?, minutes: Int?,
              reset: Date?, model: String? = nil) {
            guard let percent, percent.isFinite, percent >= 0 else { return nil }
            self.id = id
            self.pool = String(pool.prefix(80))
            self.usedPercent = min(100, percent)
            self.minutes = minutes.flatMap { $0 > 0 ? $0 : nil }
            self.model = model
            self.resetsAt = reset.flatMap { $0 <= Date.distantFuture ? $0 : nil }
            switch self.minutes {
            case 300: self.label = "5 hours"
            case 10080: self.label = "Weekly"
            case let duration? where duration % 1440 == 0: self.label = "\(duration / 1440)d"
            case let duration? where duration % 60 == 0: self.label = "\(duration / 60)h"
            case let duration?: self.label = "\(duration) min"
            default: self.label = String((label ?? "Usage").prefix(80))
            }
        }
    }

    public private(set) var windows: [Window]
    public let plan: String?
    public let checkedAt: Date

    public init(windows: [Window], plan: String? = nil) {
        self.windows = windows
        self.plan = plan.map { String($0.prefix(60)) }
        self.checkedAt = Date()
    }

    public func primary(for modelID: String?, providerID: NativeAgentProviderID? = nil) -> Window? {
        let model = modelID?.lowercased() ?? ""
        let matching = windows.filter {
            guard let key = $0.model else { return false }
            return key.split(separator: "/").contains { model == $0 || model.hasPrefix($0 + "-") }
        }
        let candidates = matching.isEmpty ? windows.filter { $0.model == nil } : matching
        guard let first = candidates.first else { return nil }
        let pool = candidates.filter { $0.pool == first.pool }
        if providerID == .antigravity, let weekly = pool.first(where: { $0.minutes == 10080 }) {
            return weekly
        }
        return pool.min {
            ($0.minutes ?? .max) < ($1.minutes ?? .max)
        }
    }

    public mutating func discardExpired(at now: Date) {
        windows.removeAll { ($0.resetsAt ?? .distantFuture) <= now }
    }
}
