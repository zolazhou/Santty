import Foundation

extension AgentSubscriptionUsage {
    private static func resetDate(_ value: AgentJSONValue?) -> Date? {
        guard let text = value?.stringValue else { return nil }
        return (try? Date(text, strategy: .iso8601)) ??
            (try? Date(text, strategy: .iso8601.time(includingFractionalSeconds: true)))
    }

    public static func acp(_ response: AgentJSONValue) -> Self? {
        guard let pools = response["pools"]?.arrayValue else { return nil }
        var windows = [Window]()
        for pool in pools.prefix(64) where pool["state"]?.stringValue != "unavailable" {
            guard let key = pool["poolId"]?.stringValue else { continue }
            for meter in (pool["meters"]?.arrayValue ?? []).prefix(64 - windows.count) {
                guard let id = meter["meterId"]?.stringValue else { continue }
                var percent = meter["usedPercent"]?.doubleValue
                if percent == nil, let limit = meter["limit"]?.doubleValue, limit > 0 {
                    if let used = meter["used"]?.doubleValue {
                        percent = used / limit * 100
                    } else if let remaining = meter["remaining"]?.doubleValue {
                        percent = (1 - remaining / limit) * 100
                    }
                }
                let duration = meter["window"]?.stringValue
                let minutes = ["PT5H": 300, "P1D": 1440, "P7D": 10080, "P1W": 10080][duration ?? ""]
                if let window = Window("\(key)/\(id)", pool: pool["label"]?.stringValue ?? key,
                                       label: meter["label"]?.stringValue ?? duration ?? id,
                                       percent: percent, minutes: minutes, reset: resetDate(meter["resetsAt"])) {
                    windows.append(window)
                }
            }
        }
        return Self(windows: windows)
    }

    public static func antigravity(_ response: AgentJSONValue) -> Self? {
        guard let groups = response["command"]?["data"]?["groups"]?.arrayValue else { return nil }
        var windows = [Window]()
        for group in groups.prefix(64) {
            for bucket in (group["buckets"]?.arrayValue ?? []).prefix(64 - windows.count) {
                guard let id = bucket["id"]?.stringValue,
                      let remaining = bucket["remaining_fraction"]?.doubleValue, (0...1).contains(remaining)
                else { continue }
                let duration = bucket["window"]?.stringValue
                let reset = resetDate(bucket["reset_time"])
                // An untouched bucket may use the Unix epoch as a sentinel.
                let model = id.hasPrefix("gemini-") ? "gemini" : id.hasPrefix("3p-") ? "claude/gpt" : nil
                if let window = Window(id, pool: group["name"]?.stringValue ?? "Antigravity",
                                       label: duration, percent: 100 - remaining * 100,
                                       minutes: ["5h": 300, "weekly": 10080][duration ?? ""],
                                       reset: reset == Date(timeIntervalSince1970: 0) ? nil : reset, model: model) {
                    windows.append(window)
                }
            }
        }
        return Self(windows: windows)
    }

    public static func codex(_ response: AgentJSONValue, updating previous: Self? = nil) -> Self? {
        guard let base = response["rateLimits"], base.objectValue != nil else { return nil }
        let buckets = response["rateLimitsByLimitId"]?.objectValue ?? [:]
        var windows = previous?.windows ?? []
        var plan = previous?.plan
        let defaultID = base["limitId"]?.stringValue ?? "codex"
        var keys = buckets.keys.sorted()
        if !keys.contains(defaultID) { keys.append(defaultID) }
        if let index = keys.firstIndex(of: "codex") { keys.swapAt(0, index) }
        for key in keys.prefix(64) {
            let bucket = buckets[key] ?? base
            plan = bucket["planType"]?.stringValue ?? plan
            let pool = key == "codex" ? "Codex" : key
            for slot in ["primary", "secondary"] {
                let id = "\(key)/\(slot)"
                let index = windows.firstIndex { $0.id == id }
                let existing = index.map { windows[$0] }
                let value = bucket[slot]
                let reset = value?["resetsAt"]?.doubleValue.map(Date.init(timeIntervalSince1970:))
                guard let window = Window(id, pool: bucket["limitName"]?.stringValue ?? existing?.pool ?? pool,
                                          label: slot.capitalized, percent: value?["usedPercent"]?.doubleValue,
                                          minutes: value?["windowDurationMins"]?.intValue ?? existing?.minutes,
                                          reset: reset ?? existing?.resetsAt,
                                          model: bucket["normalModelSlug"]?.stringValue ?? existing?.model)
                else { continue }
                if let index { windows[index] = window }
                else if windows.count < 128 { windows.append(window) }
            }
        }
        return Self(windows: windows, plan: plan)
    }
}
