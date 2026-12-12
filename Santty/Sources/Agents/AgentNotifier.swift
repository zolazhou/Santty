import Foundation
import UserNotifications

@MainActor
final class AgentNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AgentNotifier()
    var onActivate: ((AgentSessionTarget) -> Void)?
    var onReadMessage: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func notifyAgent(_ message: AgentMessage) {
        guard let request = request(for: message) else { return }
        deliver(request)
    }

    private func deliver(_ request: UNNotificationRequest) {
        Task { [weak self] in
            let center = UNUserNotificationCenter.current()
            do {
                guard try await center.requestAuthorization(options: [.alert, .sound]) else { return }
                try await center.add(request)
            } catch { self?.onError?(error.localizedDescription) }
        }
    }

    static func nativeAgentPaneID(from userInfo: [AnyHashable: Any]) -> UUID? {
        guard let raw = userInfo["nativeAgentPaneID"] as? String else { return nil }
        return UUID(uuidString: raw)
    }

    func request(for message: AgentMessage) -> UNNotificationRequest? {
        let content = UNMutableNotificationContent()
        content.title = shortened(message.title)
        let contextText = [message.context.location, message.context.paneName].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: " › ")
        content.body = shortened([contextText.isEmpty ? nil : contextText, message.body].compactMap { $0 }.joined(separator: ": "))
        content.sound = .default

        switch message.target {
        case let .herdr(binding):
            guard let target = try? JSONEncoder().encode(binding).base64EncodedString() else { return nil }
            content.userInfo = ["herdrTarget": target]
            return UNNotificationRequest(identifier: "herdr.agent." + message.id, content: content, trigger: nil)
        case let .nativePane(paneID):
            content.userInfo = ["nativeAgentPaneID": paneID.uuidString]
            return UNNotificationRequest(identifier: "native.agent." + message.id, content: content, trigger: nil)
        case let .daemonThread(threadID):
            content.userInfo = ["daemonThreadID": threadID.uuidString]
            return UNNotificationRequest(identifier: "daemon.agent." + message.id, content: content, trigger: nil)
        case let .remoteDaemonThread(coreID, threadID):
            content.userInfo = [
                "daemonThreadID": threadID.uuidString,
                "remoteDaemonCoreID": coreID,
            ]
            return UNNotificationRequest(identifier: "daemon.agent." + message.id, content: content, trigger: nil)
        }
    }

    static func daemonThreadID(from userInfo: [AnyHashable: Any]) -> UUID? {
        guard let raw = userInfo["daemonThreadID"] as? String else { return nil }
        return UUID(uuidString: raw)
    }

    static func target(from userInfo: [AnyHashable: Any]) -> HerdrTerminalBinding? {
        guard let encoded = userInfo["herdrTarget"] as? String, encoded.utf8.count <= 16384,
              let data = Data(base64Encoded: encoded),
              let binding = try? JSONDecoder().decode(HerdrTerminalBinding.self, from: data),
              !binding.coreID.isEmpty, binding.coreID.utf8.count <= 128,
              binding.coreID.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil,
              binding.address.range(of: "^t[0-9a-z]+$", options: .regularExpression) != nil else { return nil }
        return binding
    }

    static func sessionTarget(from userInfo: [AnyHashable: Any]) -> AgentSessionTarget? {
        if let binding = target(from: userInfo) {
            return .herdr(binding)
        }
        if let paneID = nativeAgentPaneID(from: userInfo) {
            return .nativePane(paneID)
        }
        if let threadID = daemonThreadID(from: userInfo) {
            if let coreID = userInfo["remoteDaemonCoreID"] as? String, !coreID.isEmpty {
                return .remoteDaemonThread(coreID: coreID, threadID: threadID)
            }
            return .daemonThread(threadID)
        }
        return nil
    }

    nonisolated static func messageID(fromNotificationIdentifier identifier: String) -> String? {
        if identifier.hasPrefix("herdr.agent.") {
            return String(identifier.dropFirst("herdr.agent.".count))
        }
        if identifier.hasPrefix("native.agent.") {
            return String(identifier.dropFirst("native.agent.".count))
        }
        if identifier.hasPrefix("daemon.agent.") {
            return String(identifier.dropFirst("daemon.agent.".count))
        }
        return nil
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            let info = response.notification.request.content.userInfo
            let messageID = Self.messageID(fromNotificationIdentifier: response.notification.request.identifier)
            let encoded = info["herdrTarget"] as? String
            let nativePaneIDString = info["nativeAgentPaneID"] as? String
            let daemonThreadIDString = info["daemonThreadID"] as? String
            let remoteDaemonCoreID = info["remoteDaemonCoreID"] as? String
            Task { @MainActor [weak self] in
                if let encoded, let binding = Self.target(from: ["herdrTarget": encoded]) {
                    if let messageID { self?.onReadMessage?(messageID) }
                    self?.onActivate?(.herdr(binding))
                } else if let nativePaneIDString, let paneID = UUID(uuidString: nativePaneIDString) {
                    if let messageID { self?.onReadMessage?(messageID) }
                    self?.onActivate?(.nativePane(paneID))
                } else if let daemonThreadIDString, let threadID = UUID(uuidString: daemonThreadIDString) {
                    if let messageID { self?.onReadMessage?(messageID) }
                    if let remoteDaemonCoreID, !remoteDaemonCoreID.isEmpty {
                        self?.onActivate?(.remoteDaemonThread(coreID: remoteDaemonCoreID, threadID: threadID))
                    } else {
                        self?.onActivate?(.daemonThread(threadID))
                    }
                }
            }
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    private func shortened(_ value: String) -> String {
        let text = value.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > 180 ? String(text.prefix(177)) + "…" : text
    }
}
