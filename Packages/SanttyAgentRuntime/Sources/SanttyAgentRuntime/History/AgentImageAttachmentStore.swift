import Foundation

/// Content-addressed local store for user-attached images in Native Agent threads.
///
/// Copies external image files (e.g. CleanShot screenshots, `/tmp`, Desktop) into
/// Santty's private `~/.santty/threads/attachments/` directory
/// keyed by SHA-256 digest so historical thumbnails, lightbox previews, and copied
/// `@"..."` prompts never break when the original file is moved or cleaned up.
public final class AgentImageAttachmentStore: Sendable {
    public static let maxArchiveBytes = 25 * 1024 * 1024
    private static let logger = AgentRuntimeLogger(subsystem: "dev.santty", category: "AgentImageAttachmentStore")
    private static let allowedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "tiff", "tif", "bmp", "avif",
    ]

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory.standardizedFileURL
    }

    /// Returns `true` when `path` refers to a direct file inside this store's directory.
    public func isManagedPath(_ path: String) -> Bool {
        let managedDir = Self.canonicalPath(for: directory)
        let candidateParent = Self.canonicalPath(
            for: URL(fileURLWithPath: path).standardizedFileURL.deletingLastPathComponent()
        )
        return candidateParent == managedDir
    }

    private static func canonicalPath(for url: URL) -> String {
        let standardized = url.standardizedFileURL
        let fm = FileManager.default
        var current = standardized
        var trailingComponents: [String] = []
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            trailingComponents.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in trailingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        let path = resolved.path
        return path.hasSuffix("/") ? path : path + "/"
    }

    /// Archives an existing local image into the managed attachments directory and returns
    /// its durable file URL. Returns `nil` when the source file cannot be read or exceeds
    /// `maxArchiveBytes`. Already-managed existing files are returned in O(1) without rewriting.
    public func archiveImage(at sourceURL: URL) -> URL? {
        guard sourceURL.isFileURL else { return nil }
        let standardized = sourceURL.standardizedFileURL
        let fm = FileManager.default

        if isManagedPath(standardized.path), fm.fileExists(atPath: standardized.path) {
            return standardized
        }

        let resolvedSource = standardized.resolvingSymlinksInPath()
        guard let attrs = try? fm.attributesOfItem(atPath: resolvedSource.path),
              let fileType = attrs[.type] as? FileAttributeType,
              fileType == .typeRegular,
              let fileSize = attrs[.size] as? Int,
              fileSize > 0,
              fileSize <= Self.maxArchiveBytes
        else {
            return nil
        }

        guard let data = try? Data(contentsOf: resolvedSource, options: .mappedIfSafe),
              !data.isEmpty,
              data.count <= Self.maxArchiveBytes
        else {
            return nil
        }

        let digestHex = PlatformSHA256.prefixHex(for: data, byteCount: 16)
        let ext = Self.normalizedExtension(for: standardized)
        let destURL = directory.appendingPathComponent("\(digestHex).\(ext)")

        if fm.fileExists(atPath: destURL.path) {
            return destURL.standardizedFileURL
        }

        do {
            try ensureDirectoryExists()
            let tempURL = directory.appendingPathComponent(".\(digestHex).\(UUID().uuidString).tmp")
            try data.write(to: tempURL, options: [])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)

            do {
                try fm.moveItem(at: tempURL, to: destURL)
            } catch {
                // Another writer may have concurrently materialized the same content hash.
                try? fm.removeItem(at: tempURL)
                if fm.fileExists(atPath: destURL.path) {
                    return destURL.standardizedFileURL
                }
                throw error
            }
            return destURL.standardizedFileURL
        } catch {
            Self.logger.error("Failed to archive agent image: \(error.localizedDescription)")
            return nil
        }
    }

    /// Removes a managed image file when it is no longer referenced by any persisted thread.
    /// Strictly refuses to touch any path outside `directory`.
    @discardableResult
    public func removeManagedImage(atPath path: String) -> Bool {
        guard isManagedPath(path) else { return false }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardized.path) else { return false }
        do {
            try FileManager.default.removeItem(at: standardized)
            return true
        } catch {
            Self.logger.error("Failed to remove orphan agent image: \(error.localizedDescription)")
            return false
        }
    }

    private func ensureDirectoryExists() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private static func normalizedExtension(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if allowedExtensions.contains(ext) {
            return ext
        }
        return "png"
    }
}
