import Foundation

public enum AgentPromptDelivery: String, Codable, Sendable, Equatable {
    case standard
    case steer
    case followUp
}

public struct AgentPromptAttachment: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let url: URL
    public let displayName: String
    public let isImage: Bool
    public let mimeType: String?

    public init(
        id: UUID = UUID(),
        url: URL,
        displayName: String? = nil,
        isImage: Bool? = nil,
        mimeType: String? = nil
    ) {
        let standardized = url.standardizedFileURL
        self.id = id
        self.url = standardized
        self.displayName = displayName ?? standardized.lastPathComponent
        let detected = AgentMimeTypeResolver.detect(pathExtension: standardized.pathExtension)
        let resolvedIsImage = isImage ?? detected.isImage
        self.isImage = resolvedIsImage
        self.mimeType = mimeType ?? (resolvedIsImage
            ? (detected.mimeType ?? "image/png")
            : detected.mimeType)
    }

    public func displayPath(relativeTo workingDirectory: String) -> String {
        let filePath = url.path
        let normalizedRoot = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
        if normalizedRoot != "/", filePath.hasPrefix(normalizedRoot + "/") {
            return String(filePath.dropFirst(normalizedRoot.count + 1))
        }
        return filePath
    }
}
