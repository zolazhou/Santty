import Dispatch
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(dnssd)
import dnssd
#endif

/// Zero-dependency RFC 6455 WebSocket + HTTP pairing server for `santtyd` (macOS + Static Linux).
/// Supports:
/// - `GET /health` — minimal liveness probe
/// - `POST /pair` — exchanges a one-time pairing code for a per-device Bearer token
/// - `GET /ws` — authenticated WebSocket upgrade carrying Text (JSON-RPC) + Binary (`HerdrBridgeFrame`)
public actor MobileWebSocketServer {
    private static let logger = AgentRuntimeLogger(category: "MobileWebSocketServer")
    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    public let authStore: MobileAuthStore
    private let daemonIDProvider: @Sendable () async -> String
    private let onAuthenticatedConnection: @Sendable (String, WebSocketServerConnection) async -> Void

    private var listeningFD: Int32 = -1
    private var acceptQueue: DispatchQueue?
    private var isListening = false
    private var currentBindHost: String = MobileServerConfiguration.defaultBindHost
    private var currentPort: UInt16 = MobileServerConfiguration.defaultPort
    private var lastError: String?
    #if canImport(dnssd)
    private var bonjourRef: DNSServiceRef?
    #endif

    public init(
        authStore: MobileAuthStore,
        daemonIDProvider: @escaping @Sendable () async -> String,
        onAuthenticatedConnection: @escaping @Sendable (String, WebSocketServerConnection) async -> Void
    ) {
        self.authStore = authStore
        self.daemonIDProvider = daemonIDProvider
        self.onAuthenticatedConnection = onAuthenticatedConnection
    }

    public func status(relayStatus: MobileRelayStatus? = nil) async -> MobileServerStatus {
        let cfg = await authStore.currentConfig()
        let daemonID = await daemonIDProvider()
        let effectivePort = isListening ? currentPort : cfg.port
        let hostPubKey = await authStore.hostPubKeyBase64URL()
        let relayHostID = await authStore.relayHostID()
        let endpoints = await authStore.advertisedEndpointHints(port: effectivePort)
        return MobileServerStatus(
            enabled: cfg.enabled,
            listening: isListening,
            bindHost: isListening ? currentBindHost : cfg.bindHost,
            port: effectivePort,
            hostName: MobileAuthStore.currentHostDisplayName(),
            daemonID: daemonID,
            hostID: cfg.hostID,
            hostPubKey: hostPubKey,
            relayHostID: relayHostID,
            addresses: MobileAuthStore.localHostAddresses(),
            endpoints: endpoints,
            devices: cfg.devices.map(\.summary),
            lastError: lastError,
            relay: relayStatus
        )
    }

    public func endpointsSnapshot() async -> MobileHostEndpointsResult {
        let cfg = await authStore.currentConfig()
        let effectivePort = isListening ? currentPort : cfg.port
        let hostPubKey = await authStore.hostPubKeyBase64URL()
        let relayHostID = await authStore.relayHostID()
        let endpoints = await authStore.advertisedEndpointHints(port: effectivePort)
        return MobileHostEndpointsResult(
            hostID: cfg.hostID,
            hostName: MobileAuthStore.currentHostDisplayName(),
            port: effectivePort,
            hostPubKey: hostPubKey,
            relayHostID: relayHostID,
            endpoints: endpoints
        )
    }

    public func boundPort() -> UInt16? {
        isListening ? currentPort : nil
    }

    public func start(bindHost: String, port: UInt16) async throws {
        await stop()
        do {
            let (fd, actualPort) = try Self.createListeningTCPSocket(bindHost: bindHost, port: port)
            self.listeningFD = fd
            self.currentBindHost = bindHost
            self.currentPort = actualPort
            self.isListening = true
            self.lastError = nil

            let queue = DispatchQueue(label: "Santty.mobile.ws.accept", qos: .userInitiated)
            self.acceptQueue = queue
            queue.async { [weak self] in
                self?.acceptLoop(fd: fd)
            }
            let hostID = await authStore.persistentHostID()
            startBonjourIfSupported(port: actualPort, hostID: hostID)
            Self.logger.info("Mobile WebSocket gateway listening on \(bindHost):\(actualPort)")
        } catch {
            self.lastError = error.localizedDescription
            throw error
        }
    }

    public func stop() async {
        stopBonjourIfSupported()
        guard isListening || listeningFD >= 0 else { return }
        isListening = false
        let fd = listeningFD
        listeningFD = -1
        if fd >= 0 {
            _ = shutdown(fd, Int32(SHUT_RDWR))
            _ = PlatformPOSIX.close(fd: fd)
        }
        acceptQueue = nil
    }

    /// Encodes RFC 1035 DNS-SD TXT record carrying the persistent `hostID` (`hid`) and protocol version (`v`).
    public static func buildBonjourTXTRecord(hostID: String, protocolVersion: Int) -> Data {
        let entries = [
            "hid=\(hostID)",
            "v=\(protocolVersion)",
        ]
        var data = Data()
        for entry in entries {
            let bytes = Array(entry.utf8)
            guard !bytes.isEmpty, bytes.count <= 255 else { continue }
            data.append(UInt8(bytes.count))
            data.append(contentsOf: bytes)
        }
        return data
    }

    public static func parseBonjourTXTRecord(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        var idx = data.startIndex
        while idx < data.endIndex {
            let length = Int(data[idx])
            idx = data.index(after: idx)
            guard length > 0, idx + length <= data.endIndex else { break }
            let slice = data[idx..<(idx + length)]
            idx += length
            if let text = String(data: slice, encoding: .utf8),
               let eq = text.firstIndex(of: "=") {
                let key = String(text[..<eq])
                let val = String(text[text.index(after: eq)...])
                result[key] = val
            }
        }
        return result
    }

    private func startBonjourIfSupported(port: UInt16, hostID: String) {
        #if canImport(dnssd)
        var ref: DNSServiceRef?
        let hostName = MobileAuthStore.currentHostDisplayName()
        let txtData = Self.buildBonjourTXTRecord(
            hostID: hostID,
            protocolVersion: SanttyDaemonVersion.protocolVersion
        )
        let err = txtData.withUnsafeBytes { rawBuf in
            DNSServiceRegister(
                &ref,
                0,
                0,
                hostName,
                "_santty._tcp",
                nil,
                nil,
                port.bigEndian,
                UInt16(rawBuf.count),
                rawBuf.baseAddress,
                nil,
                nil
            )
        }
        if err == kDNSServiceErr_NoError {
            bonjourRef = ref
        }
        #endif
    }

    private func stopBonjourIfSupported() {
        #if canImport(dnssd)
        if let ref = bonjourRef {
            DNSServiceRefDeallocate(ref)
            bonjourRef = nil
        }
        #endif
    }

    private nonisolated func acceptLoop(fd: Int32) {
        while true {
            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(fd, sockPtr, &addrLen)
                }
            }
            if clientFD < 0 {
                let err = PlatformPOSIX.currentErrno()
                if err == EINTR { continue }
                break
            }
            UnixSocketSupport.configureSocket(clientFD)
            var noDelay: Int32 = 1
            _ = setsockopt(clientFD, Int32(IPPROTO_TCP), TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.handleClientConnection(fd: clientFD)
            }
        }
    }

    private func handleClientConnection(fd: Int32) async {
        // Apply a 10-second handshake read timeout so idle/broken HTTP peers cannot stall workers.
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let request = Self.readHTTPRequest(fd: fd) else {
            _ = PlatformPOSIX.close(fd: fd)
            return
        }

        // Clear receive timeout before upgrading to long-lived WebSocket.
        var zeroTV = timeval(tv_sec: 0, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zeroTV, socklen_t(MemoryLayout<timeval>.size))

        let pathOnly = request.target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.target

        if request.method == "GET", pathOnly == "/health" {
            let body = Data("{\"ok\":true,\"protocolVersion\":\(SanttyDaemonVersion.protocolVersion)}".utf8)
            Self.writeHTTPResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
            _ = PlatformPOSIX.close(fd: fd)
            return
        }

        if request.method == "POST", pathOnly == "/pair" {
            await handlePairRequest(fd: fd, body: request.body)
            _ = PlatformPOSIX.close(fd: fd)
            return
        }

        if request.method == "GET", pathOnly == "/ws" {
            await handleWebSocketUpgrade(fd: fd, headers: request.headers)
            return
        }

        Self.writeHTTPResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8))
        _ = PlatformPOSIX.close(fd: fd)
    }

    private func handlePairRequest(fd: Int32, body: Data) async {
        guard let pairReq = try? JSONDecoder().decode(MobilePairRequest.self, from: body) else {
            Self.writeHTTPResponse(
                fd: fd,
                status: "400 Bad Request",
                contentType: "text/plain",
                body: Data("Invalid pairing request".utf8)
            )
            return
        }
        do {
            guard let result = try await authStore.exchangePairingCode(
                pairReq.pairingCode,
                deviceName: pairReq.deviceName
            ) else {
                Self.writeHTTPResponse(
                    fd: fd,
                    status: "401 Unauthorized",
                    contentType: "text/plain",
                    body: Data("Invalid or expired pairing code".utf8)
                )
                return
            }
            let daemonID = await daemonIDProvider()
            let hostID = await authStore.persistentHostID()
            let hostPubKey = await authStore.hostPubKeyBase64URL()
            let relayHostID = await authStore.relayHostID()
            let effectivePort = isListening ? currentPort : await authStore.currentConfig().port
            let endpoints = await authStore.advertisedEndpointHints(port: effectivePort)
            let response = MobilePairResponse(
                token: result.token,
                deviceID: result.device.id,
                daemonID: daemonID,
                hostID: hostID,
                hostPubKey: hostPubKey,
                relayHostID: relayHostID,
                hostName: MobileAuthStore.currentHostDisplayName(),
                protocolVersion: SanttyDaemonVersion.protocolVersion,
                endpoints: endpoints
            )
            let payload = try JSONEncoder().encode(response)
            Self.writeHTTPResponse(fd: fd, status: "200 OK", contentType: "application/json", body: payload)
        } catch {
            Self.writeHTTPResponse(
                fd: fd,
                status: "500 Internal Server Error",
                contentType: "text/plain",
                body: Data("Failed to persist paired device".utf8)
            )
        }
    }

    private func handleWebSocketUpgrade(fd: Int32, headers: [String: String]) async {
        guard let authHeader = headers["authorization"],
              authHeader.lowercased().hasPrefix("bearer ") else {
            Self.writeHTTPResponse(
                fd: fd,
                status: "401 Unauthorized",
                contentType: "text/plain",
                body: Data("Missing Bearer token".utf8)
            )
            _ = PlatformPOSIX.close(fd: fd)
            return
        }
        let token = String(authHeader.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let device = await authStore.authenticate(bearerToken: token) else {
            Self.writeHTTPResponse(
                fd: fd,
                status: "401 Unauthorized",
                contentType: "text/plain",
                body: Data("Invalid Bearer token".utf8)
            )
            _ = PlatformPOSIX.close(fd: fd)
            return
        }

        guard let wsKey = headers["sec-websocket-key"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsKey.isEmpty else {
            Self.writeHTTPResponse(
                fd: fd,
                status: "400 Bad Request",
                contentType: "text/plain",
                body: Data("Missing Sec-WebSocket-Key".utf8)
            )
            _ = PlatformPOSIX.close(fd: fd)
            return
        }

        let acceptDigest = MobileSHA1.digest(Data((wsKey + Self.wsGUID).utf8))
        let acceptValue = Data(acceptDigest).base64EncodedString()
        let handshake = "HTTP/1.1 101 Switching Protocols\r\n"
            + "Upgrade: websocket\r\n"
            + "Connection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(acceptValue)\r\n\r\n"
        guard Self.writeAll(fd: fd, data: Data(handshake.utf8)) else {
            _ = PlatformPOSIX.close(fd: fd)
            return
        }

        let connection = WebSocketServerConnection(
            fd: fd,
            labelPrefix: "Santty.mobile.ws.\(device.id.prefix(8))"
        )
        await onAuthenticatedConnection(device.id, connection)
    }

    // MARK: - Socket & HTTP Helpers

    private struct ParsedHTTPRequest {
        let method: String
        let target: String
        let headers: [String: String]
        let body: Data
    }

    private static func createListeningTCPSocket(bindHost: String, port: UInt16) throws -> (Int32, UInt16) {
        #if canImport(Glibc)
        let sockType = Int32(SOCK_STREAM.rawValue)
        #else
        let sockType = SOCK_STREAM
        #endif
        let fd = socket(AF_INET, sockType, 0)
        guard fd >= 0 else {
            throw UnixSocketError.system(operation: "Create TCP socket", errnoValue: PlatformPOSIX.currentErrno())
        }
        UnixSocketSupport.configureSocket(fd)
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if bindHost.isEmpty || bindHost == "0.0.0.0" {
            addr.sin_addr.s_addr = INADDR_ANY.bigEndian
        } else {
            let rc = bindHost.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
            guard rc == 1 else {
                _ = PlatformPOSIX.close(fd: fd)
                throw UnixSocketError.invalidPath("Invalid IPv4 bind address: \(bindHost)")
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = PlatformPOSIX.currentErrno()
            _ = PlatformPOSIX.close(fd: fd)
            throw UnixSocketError.system(operation: "Bind TCP \(bindHost):\(port)", errnoValue: err)
        }
        guard listen(fd, 32) == 0 else {
            let err = PlatformPOSIX.currentErrno()
            _ = PlatformPOSIX.close(fd: fd)
            throw UnixSocketError.system(operation: "Listen TCP \(bindHost):\(port)", errnoValue: err)
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &boundLen)
            }
        }
        let actualPort = gotName == 0 ? UInt16(bigEndian: boundAddr.sin_port) : port
        return (fd, actualPort)
    }

    private static func readHTTPRequest(fd: Int32) -> ParsedHTTPRequest? {
        let maxHeaderBytes = 16 * 1024
        let maxBodyBytes = 16 * 1024
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 2048)
        let separator = Data([13, 10, 13, 10])

        var headerEndRange: Range<Data.Index>?
        while headerEndRange == nil {
            let n = PlatformPOSIX.read(fd: fd, buffer: &chunk, count: chunk.count)
            if n < 0 {
                if PlatformPOSIX.currentErrno() == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            buffer.append(contentsOf: chunk[..<n])
            headerEndRange = buffer.range(of: separator)
            if headerEndRange == nil, buffer.count > maxHeaderBytes {
                return nil
            }
        }
        guard let range = headerEndRange else { return nil }
        guard let headerString = String(data: buffer[..<range.lowerBound], encoding: .utf8) else { return nil }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        var body = Data(buffer[range.upperBound...])
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        guard contentLength >= 0, contentLength <= maxBodyBytes else { return nil }
        while body.count < contentLength {
            let remaining = contentLength - body.count
            let n = PlatformPOSIX.read(fd: fd, buffer: &chunk, count: min(chunk.count, remaining))
            if n < 0 {
                if PlatformPOSIX.currentErrno() == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            body.append(contentsOf: chunk[..<n])
        }
        if body.count > contentLength {
            body = Data(body.prefix(contentLength))
        }
        return ParsedHTTPRequest(method: method, target: target, headers: headers, body: body)
    }

    private static func writeHTTPResponse(fd: Int32, status: String, contentType: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var out = Data(header.utf8)
        out.append(body)
        _ = writeAll(fd: fd, data: out)
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                #if canImport(Darwin)
                let written = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                #else
                let written = send(fd, base.advanced(by: sent), raw.count - sent, Int32(MSG_NOSIGNAL))
                #endif
                if written > 0 {
                    sent += written
                } else if written < 0 {
                    if PlatformPOSIX.currentErrno() == EINTR { continue }
                    return false
                } else {
                    return false
                }
            }
            return true
        }
    }
}

/// Server-side RFC 6455 WebSocket stream over a connected TCP file descriptor.
public final class WebSocketServerConnection: SanttyDaemonBinaryStream, @unchecked Sendable {
    public let incomingLines: AsyncStream<Data>
    public let incomingBinaryFrames: AsyncStream<Data>

    private let fd: Int32
    private let maxFrameBytes: Int
    private let lineContinuation: AsyncStream<Data>.Continuation
    private let binaryContinuation: AsyncStream<Data>.Continuation
    private let readerQueue: DispatchQueue
    private let writerQueue: DispatchQueue
    private let lock = NSLock()
    private var isClosed = false

    public init(
        fd: Int32,
        labelPrefix: String = "Santty.mobile.ws",
        maxFrameBytes: Int = 64 * 1024 * 1024
    ) {
        self.fd = fd
        self.maxFrameBytes = maxFrameBytes
        let (lineStream, lineCont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        let (binStream, binCont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.incomingLines = lineStream
        self.incomingBinaryFrames = binStream
        self.lineContinuation = lineCont
        self.binaryContinuation = binCont
        self.readerQueue = DispatchQueue(label: "\(labelPrefix).reader", qos: .userInitiated)
        self.writerQueue = DispatchQueue(label: "\(labelPrefix).writer", qos: .userInitiated)
        startReader()
    }

    public func sendLine(_ data: Data) async throws {
        try await sendFrame(opcode: 0x1, payload: data)
    }

    public func sendBinaryFrame(_ data: Data) async throws {
        try await sendFrame(opcode: 0x2, payload: data)
    }

    public func close() {
        let shouldClose = lock.withLock { () -> Bool in
            if isClosed { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        _ = shutdown(fd, Int32(SHUT_RDWR))
        _ = PlatformPOSIX.close(fd: fd)
        lineContinuation.finish()
        binaryContinuation.finish()
    }

    public func diagnosticStderr() async -> String { "" }

    private func sendFrame(opcode: UInt8, payload: Data) async throws {
        let encoded = Self.encodeServerFrame(opcode: opcode, payload: payload)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            writerQueue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: UnixSocketError.closed)
                    return
                }
                if self.lock.withLock({ self.isClosed }) {
                    cont.resume(throwing: UnixSocketError.closed)
                    return
                }
                if MobileWebSocketServer.writeAll(fd: self.fd, data: encoded) {
                    cont.resume()
                } else {
                    self.close()
                    cont.resume(throwing: UnixSocketError.closed)
                }
            }
        }
    }

    private func sendControlFrameAsync(opcode: UInt8, payload: Data) {
        let encoded = Self.encodeServerFrame(opcode: opcode, payload: payload)
        writerQueue.async { [weak self] in
            guard let self, !self.lock.withLock({ self.isClosed }) else { return }
            if !MobileWebSocketServer.writeAll(fd: self.fd, data: encoded) {
                self.close()
            }
        }
    }

    private static func encodeServerFrame(opcode: UInt8, payload: Data) -> Data {
        var frame = Data()
        frame.reserveCapacity(10 + payload.count)
        frame.append(0x80 | (opcode & 0x0F))
        let count = payload.count
        if count < 126 {
            frame.append(UInt8(count))
        } else if count <= Int(UInt16.max) {
            frame.append(126)
            frame.append(UInt8((count >> 8) & 0xFF))
            frame.append(UInt8(count & 0xFF))
        } else {
            frame.append(127)
            let len64 = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        return frame
    }

    private func startReader() {
        readerQueue.async { [weak self] in
            guard let self else { return }
            self.readLoop()
            self.close()
        }
    }

    private func readLoop() {
        var fragmentedOpcode: UInt8?
        var fragmentedBuffer = Data()

        while !lock.withLock({ isClosed }) {
            guard let header = readExact(count: 2) else { return }
            let first = header[0]
            let second = header[1]
            let fin = (first & 0x80) != 0
            let opcode = first & 0x0F
            let masked = (second & 0x80) != 0
            var length = UInt64(second & 0x7F)

            if length == 126 {
                guard let ext = readExact(count: 2) else { return }
                length = (UInt64(ext[0]) << 8) | UInt64(ext[1])
            } else if length == 127 {
                guard let ext = readExact(count: 8) else { return }
                var val: UInt64 = 0
                for b in ext { val = (val << 8) | UInt64(b) }
                length = val
            }

            guard length <= UInt64(maxFrameBytes) else { return }

            var maskKey: [UInt8] = []
            if masked {
                guard let maskData = readExact(count: 4) else { return }
                maskKey = Array(maskData)
            }

            var payload: Data
            if length == 0 {
                payload = Data()
            } else {
                guard let raw = readExact(count: Int(length)) else { return }
                payload = raw
            }

            if masked, !payload.isEmpty {
                payload.withUnsafeMutableBytes { buf in
                    guard let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for i in 0..<buf.count {
                        base[i] ^= maskKey[i & 3]
                    }
                }
            }

            // Control frames (may appear mid-fragmentation per RFC 6455)
            switch opcode {
            case 0x8: // Close
                sendControlFrameAsync(opcode: 0x8, payload: Data())
                return
            case 0x9: // Ping -> Pong
                sendControlFrameAsync(opcode: 0xA, payload: payload)
                continue
            case 0xA: // Pong
                continue
            case 0x1, 0x2:
                if fin {
                    deliverMessage(opcode: opcode, data: payload)
                } else {
                    fragmentedOpcode = opcode
                    fragmentedBuffer = payload
                }
            case 0x0: // Continuation
                guard let currentOp = fragmentedOpcode else { return }
                guard fragmentedBuffer.count + payload.count <= maxFrameBytes else { return }
                fragmentedBuffer.append(payload)
                if fin {
                    deliverMessage(opcode: currentOp, data: fragmentedBuffer)
                    fragmentedOpcode = nil
                    fragmentedBuffer = Data()
                }
            default:
                return
            }
        }
    }

    private func deliverMessage(opcode: UInt8, data: Data) {
        if opcode == 0x1 {
            if !data.isEmpty {
                lineContinuation.yield(data)
            }
        } else if opcode == 0x2 {
            if !data.isEmpty {
                binaryContinuation.yield(data)
            }
        }
    }

    private func readExact(count: Int) -> Data? {
        guard count > 0 else { return Data() }
        var out = Data(count: count)
        let ok = out.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var received = 0
            while received < count {
                let n = PlatformPOSIX.read(fd: fd, buffer: base.advanced(by: received), count: count - received)
                if n > 0 {
                    received += n
                } else if n < 0 {
                    if PlatformPOSIX.currentErrno() == EINTR { continue }
                    return false
                } else {
                    return false
                }
            }
            return true
        }
        return ok ? out : nil
    }
}

/// Pure-Swift FIPS 180-4 SHA-1 used strictly for RFC 6455 `Sec-WebSocket-Accept` handshake derivation.
enum MobileSHA1 {
    static func digest(_ data: Data) -> [UInt8] {
        var h0: UInt32 = 0x67452301
        var h1: UInt32 = 0xEFCDAB89
        var h2: UInt32 = 0x98BADCFE
        var h3: UInt32 = 0x10325476
        var h4: UInt32 = 0xC3D2E1F0

        var message = [UInt8](data)
        let bitLength = UInt64(message.count) &* 8
        message.append(0x80)
        while (message.count % 64) != 56 {
            message.append(0)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLength >> shift) & 0xFF))
        }

        var w = [UInt32](repeating: 0, count: 80)
        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            for i in 0..<16 {
                let o = chunkStart + i * 4
                w[i] = (UInt32(message[o]) << 24)
                    | (UInt32(message[o + 1]) << 16)
                    | (UInt32(message[o + 2]) << 8)
                    | UInt32(message[o + 3])
            }
            for i in 16..<80 {
                w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1)
            }

            var a = h0, b = h1, c = h2, d = h3, e = h4
            for i in 0..<80 {
                let f: UInt32
                let k: UInt32
                switch i {
                case 0..<20:
                    f = (b & c) | ((~b) & d)
                    k = 0x5A827999
                case 20..<40:
                    f = b ^ c ^ d
                    k = 0x6ED9EBA1
                case 40..<60:
                    f = (b & c) | (b & d) | (c & d)
                    k = 0x8F1BBCDC
                default:
                    f = b ^ c ^ d
                    k = 0xCA62C1D6
                }
                let temp = rotl(a, 5) &+ f &+ e &+ k &+ w[i]
                e = d
                d = c
                c = rotl(b, 30)
                b = a
                a = temp
            }
            h0 = h0 &+ a
            h1 = h1 &+ b
            h2 = h2 &+ c
            h3 = h3 &+ d
            h4 = h4 &+ e
        }

        var out: [UInt8] = []
        out.reserveCapacity(20)
        for word in [h0, h1, h2, h3, h4] {
            out.append(UInt8((word >> 24) & 0xFF))
            out.append(UInt8((word >> 16) & 0xFF))
            out.append(UInt8((word >> 8) & 0xFF))
            out.append(UInt8(word & 0xFF))
        }
        return out
    }

    private static func rotl(_ v: UInt32, _ bits: UInt32) -> UInt32 {
        (v << bits) | (v >> (32 - bits))
    }
}
