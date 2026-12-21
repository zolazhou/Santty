import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(CryptoKit)
import CryptoKit
#endif

#if canImport(os)
import os
#endif

/// Cross-platform POSIX wrappers shared across macOS (`Darwin`) and Linux (`Glibc` / `Musl`).
public enum PlatformPOSIX {
    public static func currentErrno() -> Int32 {
        #if canImport(Darwin)
        Darwin.errno
        #elseif canImport(Glibc)
        Glibc.errno
        #elseif canImport(Musl)
        Musl.errno
        #endif
    }

    public static func read(fd: Int32, buffer: UnsafeMutableRawPointer, count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.read(fd, buffer, count)
        #elseif canImport(Glibc)
        Glibc.read(fd, buffer, count)
        #elseif canImport(Musl)
        Musl.read(fd, buffer, count)
        #endif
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

    public static func write(fd: Int32, buffer: UnsafeRawPointer, count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.write(fd, buffer, count)
        #elseif canImport(Glibc)
        Glibc.write(fd, buffer, count)
        #elseif canImport(Musl)
        Musl.write(fd, buffer, count)
        #endif
    }

    @discardableResult
    public static func close(fd: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.close(fd)
        #elseif canImport(Glibc)
        Glibc.close(fd)
        #elseif canImport(Musl)
        Musl.close(fd)
        #endif
    }

    @discardableResult
    public static func kill(pid: Int32, signal: Int32) -> Int32 {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        return -1
        #elseif canImport(Darwin)
        Darwin.kill(pid, signal)
        #elseif canImport(Glibc)
        Glibc.kill(pid, signal)
        #elseif canImport(Musl)
        Musl.kill(pid, signal)
        #endif
    }

    public static func resolveRealpath(_ path: String) -> String? {
        #if canImport(Darwin)
        guard let cResolved = Darwin.realpath(path, nil) else { return nil }
        defer { Darwin.free(cResolved) }
        return String(cString: cResolved)
        #elseif canImport(Glibc)
        guard let cResolved = Glibc.realpath(path, nil) else { return nil }
        defer { Glibc.free(cResolved) }
        return String(cString: cResolved)
        #elseif canImport(Musl)
        guard let cResolved = Musl.realpath(path, nil) else { return nil }
        defer { Musl.free(cResolved) }
        return String(cString: cResolved)
        #endif
    }

    public static func lstatExists(_ path: String) -> (exists: Bool, errnoValue: Int32) {
        var st = stat()
        #if canImport(Darwin)
        if Darwin.lstat(path, &st) == 0 { return (true, 0) }
        return (false, Darwin.errno)
        #elseif canImport(Glibc)
        if Glibc.lstat(path, &st) == 0 { return (true, 0) }
        return (false, Glibc.errno)
        #elseif canImport(Musl)
        if Musl.lstat(path, &st) == 0 { return (true, 0) }
        return (false, Musl.errno)
        #endif
    }

    public static func errorString(_ code: Int32) -> String {
        #if canImport(Darwin)
        String(cString: Darwin.strerror(code))
        #elseif canImport(Glibc)
        String(cString: Glibc.strerror(code))
        #elseif canImport(Musl)
        String(cString: Musl.strerror(code))
        #endif
    }

    public static func getCurrentUID() -> UInt32 {
        #if canImport(Darwin)
        Darwin.getuid()
        #elseif canImport(Glibc)
        Glibc.getuid()
        #elseif canImport(Musl)
        Musl.getuid()
        #endif
    }
}

/// Cross-platform SHA-256 helper: uses `CryptoKit` on Apple platforms and a pure-Swift
/// FIPS 180-4 implementation on Linux (zero external C/BoringSSL dependencies).
public enum PlatformSHA256 {
    public static func digest(_ data: Data) -> [UInt8] {
        #if canImport(CryptoKit)
        return Array(CryptoKit.SHA256.hash(data: data))
        #else
        return pureSwiftSHA256(data)
        #endif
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

    public static func pureSwiftSHA256(_ data: Data) -> [UInt8] {
        let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
        ]
        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ]

        var message = [UInt8](data)
        let bitLength = UInt64(message.count) &* 8
        message.append(0x80)
        while (message.count % 64) != 56 {
            message.append(0)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLength >> shift) & 0xff))
        }

        var w = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            for i in 0..<16 {
                let offset = chunkStart + i * 4
                w[i] = (UInt32(message[offset]) << 24)
                    | (UInt32(message[offset + 1]) << 16)
                    | (UInt32(message[offset + 2]) << 8)
                    | UInt32(message[offset + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h[0], b = h[1], c = h[2], d = h[3]
            var e = h[4], f = h[5], g = h[6], hh = h[7]

            for i in 0..<64 {
                let S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = hh &+ S1 &+ ch &+ k[i] &+ w[i]
                let S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = S0 &+ maj

                hh = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }

            h[0] = h[0] &+ a
            h[1] = h[1] &+ b
            h[2] = h[2] &+ c
            h[3] = h[3] &+ d
            h[4] = h[4] &+ e
            h[5] = h[5] &+ f
            h[6] = h[6] &+ g
            h[7] = h[7] &+ hh
        }

        var out: [UInt8] = []
        out.reserveCapacity(32)
        for word in h {
            out.append(UInt8((word >> 24) & 0xff))
            out.append(UInt8((word >> 16) & 0xff))
            out.append(UInt8((word >> 8) & 0xff))
            out.append(UInt8(word & 0xff))
        }
        return out
    }

    private static func rotr(_ value: UInt32, _ bits: UInt32) -> UInt32 {
        (value >> bits) | (value << (32 - bits))
    }
}

/// Cross-platform structured logger using `os.Logger` on Apple platforms and stderr on Linux.
public struct AgentRuntimeLogger: Sendable {
    public let subsystem: String
    public let category: String

    public init(subsystem: String = "dev.santty", category: String) {
        self.subsystem = subsystem
        self.category = category
    }

    public func info(_ message: String) {
        #if canImport(os)
        let logger = Logger(subsystem: subsystem, category: category)
        logger.info("\(message, privacy: .public)")
        #else
        Self.writeStderr("[\(category)] INFO: \(message)\n")
        #endif
    }

    public func warning(_ message: String) {
        #if canImport(os)
        let logger = Logger(subsystem: subsystem, category: category)
        logger.warning("\(message, privacy: .public)")
        #else
        Self.writeStderr("[\(category)] WARN: \(message)\n")
        #endif
    }

    public func error(_ message: String) {
        #if canImport(os)
        let logger = Logger(subsystem: subsystem, category: category)
        logger.error("\(message, privacy: .public)")
        #else
        Self.writeStderr("[\(category)] ERROR: \(message)\n")
        #endif
    }

    private static func writeStderr(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = PlatformPOSIX.write(fd: STDERR_FILENO, buffer: base, count: raw.count)
        }
    }
}

/// Pure-Swift file extension to image/MIME detector replacing Apple-only `UniformTypeIdentifiers`.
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
