import Foundation

import Darwin
import CryptoKit
import os

public enum PlatformPOSIX {
    public static func currentErrno() -> Int32 {
        Darwin.errno
    }

    public static func read(fd: Int32, buffer: UnsafeMutableRawPointer, count: Int) -> Int {
        Darwin.read(fd, buffer, count)
    }

    public static func readLines(fd: Int32, maxLineBytes: Int, into continuation: AsyncStream<Data>.Continuation) {
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)

        func emitLine() {
            if pending.last == 13 { pending.removeLast() }
            if !pending.isEmpty { continuation.yield(pending) }
            pending = Data()
        }

        while true {
            let count = read(fd: fd, buffer: &chunk, count: chunk.count)
            if count < 0 {
                if currentErrno() == EINTR { continue }
                return
            }
            if count == 0 {
                emitLine()
                return
            }
            // Search only new bytes. Rescanning a growing session snapshot is quadratic.
            var bytes = chunk[..<count]
            while !bytes.isEmpty {
                let end = bytes.firstIndex(of: 10) ?? bytes.endIndex
                pending.append(contentsOf: bytes[..<end])
                guard pending.count <= maxLineBytes else { return }
                if end == bytes.endIndex { break }
                emitLine()
                bytes = bytes[(end + 1)...]
            }
        }
    }

    @discardableResult
    public static func close(fd: Int32) -> Int32 {
        Darwin.close(fd)
    }

    @discardableResult
    public static func kill(pid: Int32, signal: Int32) -> Int32 {
        #if os(macOS)
        Darwin.kill(pid, signal)
        #else
        return -1
        #endif
    }

    public static func resolveRealpath(_ path: String) -> String? {
        guard let cResolved = Darwin.realpath(path, nil) else { return nil }
        defer { Darwin.free(cResolved) }
        return String(cString: cResolved)
    }

    public static func lstatExists(_ path: String) -> (exists: Bool, errnoValue: Int32) {
        var st = stat()
        if Darwin.lstat(path, &st) == 0 { return (true, 0) }
        return (false, Darwin.errno)
    }

    public static func errorString(_ code: Int32) -> String {
        String(cString: Darwin.strerror(code))
    }

    public static func getCurrentUID() -> UInt32 {
        Darwin.getuid()
    }
}

public enum PlatformSHA256 {
    public static func digest(_ data: Data) -> [UInt8] {
        return Array(CryptoKit.SHA256.hash(data: data))
    }

    public static func prefixHex(for data: Data, byteCount: Int) -> String {
        let bytes = digest(data)
        let count = min(byteCount, bytes.count)
        var hex = ""
        hex.reserveCapacity(count * 2)
        for idx in 0..<count {
            let byte = bytes[idx]
            hex.append(hexDigit(byte >> 4))
            hex.append(hexDigit(byte & 0x0F))
        }
        return hex
    }

    private static func hexDigit(_ nibble: UInt8) -> Character {
        switch nibble {
        case 0...9: return Character(UnicodeScalar(48 + UInt32(nibble))!)
        default: return Character(UnicodeScalar(87 + UInt32(nibble))!)
        }
    }
}

public struct AgentRuntimeLogger: Sendable {
    public let subsystem: String
    public let category: String

    public init(subsystem: String = "dev.santty", category: String) {
        self.subsystem = subsystem
        self.category = category
    }

    public func info(_ message: String) {
        let logger = Logger(subsystem: subsystem, category: category)
        logger.info("\(message, privacy: .public)")
    }

    public func warning(_ message: String) {
        let logger = Logger(subsystem: subsystem, category: category)
        logger.warning("\(message, privacy: .public)")
    }

    public func error(_ message: String) {
        let logger = Logger(subsystem: subsystem, category: category)
        logger.error("\(message, privacy: .public)")
    }
}

public enum AgentMimeTypeResolver {
    private static let imageMimeByExtension: [String: String] = [
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "webp": "image/webp",
        "gif": "image/gif",
        "heic": "image/heic",
        "heif": "image/heif",
        "tiff": "image/tiff",
        "tif": "image/tiff",
        "bmp": "image/bmp",
        "avif": "image/avif",
        "svg": "image/svg+xml",
        "ico": "image/x-icon",
    ]

    private static let nonImageMimeByExtension: [String: String] = [
        "txt": "text/plain",
        "md": "text/markdown",
        "markdown": "text/markdown",
        "json": "application/json",
        "jsonl": "application/x-ndjson",
        "yaml": "application/yaml",
        "yml": "application/yaml",
        "toml": "application/toml",
        "xml": "application/xml",
        "html": "text/html",
        "htm": "text/html",
        "css": "text/css",
        "js": "text/javascript",
        "mjs": "text/javascript",
        "ts": "text/typescript",
        "tsx": "text/tsx",
        "swift": "text/x-swift",
        "py": "text/x-python",
        "rs": "text/x-rust",
        "go": "text/x-go",
        "c": "text/x-c",
        "h": "text/x-c",
        "cpp": "text/x-c++",
        "sh": "text/x-shellscript",
        "zsh": "text/x-shellscript",
        "pdf": "application/pdf",
        "csv": "text/csv",
        "zip": "application/zip",
    ]

    public static func detect(pathExtension: String) -> (isImage: Bool, mimeType: String?) {
        let ext = pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let imageMime = imageMimeByExtension[ext] {
            return (true, imageMime)
        }
        return (false, nonImageMimeByExtension[ext])
    }
}
