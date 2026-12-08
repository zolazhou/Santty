import Darwin
import Foundation

/// Minimal MessagePack value representation supporting Neovim RPC requests and responses.
enum MsgPackValue: Sendable, Equatable {
    case `nil`
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case binary(Data)
    case array([MsgPackValue])
    case map([(MsgPackValue, MsgPackValue)])
    case ext(Int8, Data)

    static func == (lhs: MsgPackValue, rhs: MsgPackValue) -> Bool {
        switch (lhs, rhs) {
        case (.nil, .nil): return true
        case let (.bool(a), .bool(b)): return a == b
        case let (.int(a), .int(b)): return a == b
        case let (.uint(a), .uint(b)): return a == b
        case let (.double(a), .double(b)): return a == b
        case let (.string(a), .string(b)): return a == b
        case let (.binary(a), .binary(b)): return a == b
        case let (.array(a), .array(b)): return a == b
        case let (.map(a), .map(b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        case let (.ext(t1, d1), .ext(t2, d2)): return t1 == t2 && d1 == d2
        default: return false
        }
    }

    var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    var intValue: Int64? {
        switch self {
        case let .int(v): return v
        case let .uint(v) where v <= UInt64(Int64.max): return Int64(v)
        default: return nil
        }
    }

    var arrayValue: [MsgPackValue]? {
        if case let .array(values) = self { return values }
        return nil
    }

    func mapValue(forKey key: String) -> MsgPackValue? {
        guard case let .map(entries) = self else { return nil }
        return entries.first(where: { $0.0.stringValue == key })?.1
    }
}

enum MsgPackError: Error, Equatable, Sendable {
    case truncated
    case invalidFormat(UInt8)
    case invalidUTF8
    case payloadTooLarge
}

enum MsgPackCodec {
    private static let maxDecodeBytes = 4 * 1024 * 1024

    static func encode(_ value: MsgPackValue) -> Data {
        var out = Data()
        encode(value, into: &out)
        return out
    }

    private static func encode(_ value: MsgPackValue, into out: inout Data) {
        switch value {
        case .nil:
            out.append(0xC0)
        case let .bool(flag):
            out.append(flag ? 0xC3 : 0xC2)
        case let .int(v):
            if v >= 0 {
                encode(.uint(UInt64(v)), into: &out)
            } else if v >= -32 {
                out.append(UInt8(bitPattern: Int8(v)))
            } else if v >= Int64(Int8.min) {
                out.append(0xD0)
                out.append(UInt8(bitPattern: Int8(v)))
            } else if v >= Int64(Int16.min) {
                out.append(0xD1)
                appendBigEndian(Int16(v), to: &out)
            } else if v >= Int64(Int32.min) {
                out.append(0xD2)
                appendBigEndian(Int32(v), to: &out)
            } else {
                out.append(0xD3)
                appendBigEndian(v, to: &out)
            }
        case let .uint(v):
            if v <= 0x7F {
                out.append(UInt8(v))
            } else if v <= UInt64(UInt8.max) {
                out.append(0xCC)
                out.append(UInt8(v))
            } else if v <= UInt64(UInt16.max) {
                out.append(0xCD)
                appendBigEndian(UInt16(v), to: &out)
            } else if v <= UInt64(UInt32.max) {
                out.append(0xCE)
                appendBigEndian(UInt32(v), to: &out)
            } else {
                out.append(0xCF)
                appendBigEndian(v, to: &out)
            }
        case let .double(v):
            out.append(0xCB)
            appendBigEndian(v.bitPattern, to: &out)
        case let .string(str):
            let bytes = Data(str.utf8)
            let count = bytes.count
            if count <= 31 {
                out.append(0xA0 | UInt8(count))
            } else if count <= Int(UInt8.max) {
                out.append(0xD9)
                out.append(UInt8(count))
            } else if count <= Int(UInt16.max) {
                out.append(0xDA)
                appendBigEndian(UInt16(count), to: &out)
            } else {
                out.append(0xDB)
                appendBigEndian(UInt32(count), to: &out)
            }
            out.append(bytes)
        case let .binary(data):
            let count = data.count
            if count <= Int(UInt8.max) {
                out.append(0xC4)
                out.append(UInt8(count))
            } else if count <= Int(UInt16.max) {
                out.append(0xC5)
                appendBigEndian(UInt16(count), to: &out)
            } else {
                out.append(0xC6)
                appendBigEndian(UInt32(count), to: &out)
            }
            out.append(data)
        case let .array(items):
            let count = items.count
            if count <= 15 {
                out.append(0x90 | UInt8(count))
            } else if count <= Int(UInt16.max) {
                out.append(0xDC)
                appendBigEndian(UInt16(count), to: &out)
            } else {
                out.append(0xDD)
                appendBigEndian(UInt32(count), to: &out)
            }
            for item in items {
                encode(item, into: &out)
            }
        case let .map(entries):
            let count = entries.count
            if count <= 15 {
                out.append(0x80 | UInt8(count))
            } else if count <= Int(UInt16.max) {
                out.append(0xDE)
                appendBigEndian(UInt16(count), to: &out)
            } else {
                out.append(0xDF)
                appendBigEndian(UInt32(count), to: &out)
            }
            for (k, v) in entries {
                encode(k, into: &out)
                encode(v, into: &out)
            }
        case let .ext(type, data):
            let count = data.count
            switch count {
            case 1: out.append(0xD4)
            case 2: out.append(0xD5)
            case 4: out.append(0xD6)
            case 8: out.append(0xD7)
            case 16: out.append(0xD8)
            case 0...Int(UInt8.max):
                out.append(0xC7)
                out.append(UInt8(count))
            case 0...Int(UInt16.max):
                out.append(0xC8)
                appendBigEndian(UInt16(count), to: &out)
            default:
                out.append(0xC9)
                appendBigEndian(UInt32(count), to: &out)
            }
            out.append(UInt8(bitPattern: type))
            out.append(data)
        }
    }

    static func decodeOne(from data: Data, offset: inout Int) throws -> MsgPackValue {
        guard offset < data.count else { throw MsgPackError.truncated }
        let byte = data[offset]
        offset += 1

        switch byte {
        case 0x00...0x7F:
            return .uint(UInt64(byte))
        case 0x80...0x8F:
            return try decodeMap(count: Int(byte & 0x0F), from: data, offset: &offset)
        case 0x90...0x9F:
            return try decodeArray(count: Int(byte & 0x0F), from: data, offset: &offset)
        case 0xA0...0xBF:
            return try decodeString(length: Int(byte & 0x1F), from: data, offset: &offset)
        case 0xC0:
            return .nil
        case 0xC2:
            return .bool(false)
        case 0xC3:
            return .bool(true)
        case 0xC4:
            let len = Int(try readUInt8(from: data, offset: &offset))
            return .binary(try readSlice(length: len, from: data, offset: &offset))
        case 0xC5:
            let len = Int(try readUInt16(from: data, offset: &offset))
            return .binary(try readSlice(length: len, from: data, offset: &offset))
        case 0xC6:
            let len = Int(try readUInt32(from: data, offset: &offset))
            return .binary(try readSlice(length: len, from: data, offset: &offset))
        case 0xC7:
            let len = Int(try readUInt8(from: data, offset: &offset))
            let type = Int8(bitPattern: try readUInt8(from: data, offset: &offset))
            return .ext(type, try readSlice(length: len, from: data, offset: &offset))
        case 0xC8:
            let len = Int(try readUInt16(from: data, offset: &offset))
            let type = Int8(bitPattern: try readUInt8(from: data, offset: &offset))
            return .ext(type, try readSlice(length: len, from: data, offset: &offset))
        case 0xC9:
            let len = Int(try readUInt32(from: data, offset: &offset))
            let type = Int8(bitPattern: try readUInt8(from: data, offset: &offset))
            return .ext(type, try readSlice(length: len, from: data, offset: &offset))
        case 0xCA:
            let bits = try readUInt32(from: data, offset: &offset)
            return .double(Double(Float(bitPattern: bits)))
        case 0xCB:
            let bits = try readUInt64(from: data, offset: &offset)
            return .double(Double(bitPattern: bits))
        case 0xCC:
            return .uint(UInt64(try readUInt8(from: data, offset: &offset)))
        case 0xCD:
            return .uint(UInt64(try readUInt16(from: data, offset: &offset)))
        case 0xCE:
            return .uint(UInt64(try readUInt32(from: data, offset: &offset)))
        case 0xCF:
            return .uint(try readUInt64(from: data, offset: &offset))
        case 0xD0:
            return .int(Int64(Int8(bitPattern: try readUInt8(from: data, offset: &offset))))
        case 0xD1:
            return .int(Int64(Int16(bitPattern: try readUInt16(from: data, offset: &offset))))
        case 0xD2:
            return .int(Int64(Int32(bitPattern: try readUInt32(from: data, offset: &offset))))
        case 0xD3:
            return .int(Int64(bitPattern: try readUInt64(from: data, offset: &offset)))
        case 0xD4:
            let type = Int8(bitPattern: try readUInt8(from: data, offset: &offset))
            return .ext(type, try readSlice(length: 1, from: data, offset: &offset))
        case 0xD5:
            let type = Int8(bitPattern: try readUInt8(from: data, offset: &offset))
            return .ext(type, try readSlice(length: 2, from: data, offset: &offset))
        case 0xD6:
            let type = Int8(bitPattern: try readUInt8(from: data, offset: &offset))
            return .ext(type, try readSlice(length: 4, from: data, offset: &offset))
        case 0xD7:
            let type = Int8(bitPattern: try readUInt8(from: data, offset: &offset))
            return .ext(type, try readSlice(length: 8, from: data, offset: &offset))
        case 0xD8:
            let type = Int8(bitPattern: try readUInt8(from: data, offset: &offset))
            return .ext(type, try readSlice(length: 16, from: data, offset: &offset))
        case 0xD9:
            let len = Int(try readUInt8(from: data, offset: &offset))
            return try decodeString(length: len, from: data, offset: &offset)
        case 0xDA:
            let len = Int(try readUInt16(from: data, offset: &offset))
            return try decodeString(length: len, from: data, offset: &offset)
        case 0xDB:
            let len = Int(try readUInt32(from: data, offset: &offset))
            return try decodeString(length: len, from: data, offset: &offset)
        case 0xDC:
            let count = Int(try readUInt16(from: data, offset: &offset))
            return try decodeArray(count: count, from: data, offset: &offset)
        case 0xDD:
            let count = Int(try readUInt32(from: data, offset: &offset))
            return try decodeArray(count: count, from: data, offset: &offset)
        case 0xDE:
            let count = Int(try readUInt16(from: data, offset: &offset))
            return try decodeMap(count: count, from: data, offset: &offset)
        case 0xDF:
            let count = Int(try readUInt32(from: data, offset: &offset))
            return try decodeMap(count: count, from: data, offset: &offset)
        case 0xE0...0xFF:
            return .int(Int64(Int8(bitPattern: byte)))
        default:
            throw MsgPackError.invalidFormat(byte)
        }
    }

    private static func decodeString(length: Int, from data: Data, offset: inout Int) throws -> MsgPackValue {
        let slice = try readSlice(length: length, from: data, offset: &offset)
        guard let str = String(data: slice, encoding: .utf8) else {
            throw MsgPackError.invalidUTF8
        }
        return .string(str)
    }

    private static func decodeArray(count: Int, from data: Data, offset: inout Int) throws -> MsgPackValue {
        guard count >= 0, count <= maxDecodeBytes else { throw MsgPackError.payloadTooLarge }
        var items: [MsgPackValue] = []
        items.reserveCapacity(min(count, 256))
        for _ in 0..<count {
            items.append(try decodeOne(from: data, offset: &offset))
        }
        return .array(items)
    }

    private static func decodeMap(count: Int, from data: Data, offset: inout Int) throws -> MsgPackValue {
        guard count >= 0, count <= maxDecodeBytes else { throw MsgPackError.payloadTooLarge }
        var entries: [(MsgPackValue, MsgPackValue)] = []
        entries.reserveCapacity(min(count, 64))
        for _ in 0..<count {
            let key = try decodeOne(from: data, offset: &offset)
            let value = try decodeOne(from: data, offset: &offset)
            entries.append((key, value))
        }
        return .map(entries)
    }

    private static func readSlice(length: Int, from data: Data, offset: inout Int) throws -> Data {
        guard length >= 0, length <= maxDecodeBytes else { throw MsgPackError.payloadTooLarge }
        guard offset + length <= data.count else { throw MsgPackError.truncated }
        let slice = data[offset..<(offset + length)]
        offset += length
        return Data(slice)
    }

    private static func readUInt8(from data: Data, offset: inout Int) throws -> UInt8 {
        guard offset + 1 <= data.count else { throw MsgPackError.truncated }
        let value = data[offset]
        offset += 1
        return value
    }

    private static func readUInt16(from data: Data, offset: inout Int) throws -> UInt16 {
        guard offset + 2 <= data.count else { throw MsgPackError.truncated }
        let value = (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
        offset += 2
        return value
    }

    private static func readUInt32(from data: Data, offset: inout Int) throws -> UInt32 {
        guard offset + 4 <= data.count else { throw MsgPackError.truncated }
        var value: UInt32 = 0
        for i in 0..<4 {
            value = (value << 8) | UInt32(data[offset + i])
        }
        offset += 4
        return value
    }

    private static func readUInt64(from data: Data, offset: inout Int) throws -> UInt64 {
        guard offset + 8 <= data.count else { throw MsgPackError.truncated }
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(data[offset + i])
        }
        offset += 8
        return value
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to out: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
    }
}

struct NeovimInstanceInfo: Sendable, Equatable {
    let socketPath: String
    let workingDirectory: String
    let mode: String
    let isBlocking: Bool
}

enum NeovimRPCError: Error, Equatable, Sendable {
    case invalidSocketPath
    case socketCreationFailed
    case connectFailed(Int32)
    case timeout
    case ioFailed(Int32)
    case invalidResponse
    case blockedInPrompt
    case remoteError(String)
}

/// Direct pure-Swift MessagePack-RPC client over Unix domain sockets for Neovim.
/// Uses bounded non-blocking `poll()` deadlines and `SO_NOSIGPIPE` so a busy or
/// disappearing Neovim instance can never hang or crash Santty.
enum NeovimRPCClient {
    static let probeTimeout: TimeInterval = 0.4
    static let openTimeout: TimeInterval = 0.8

    /// Atomically opens a file or directory in a normal editor window inside Neovim,
    /// reusing an existing visible window if the file is already displayed, skipping
    /// floating popups/sidebars/terminal buffers, jumping to clamped `(line, col)`,
    /// and unfolding + centering (`zvzz`).
    static let openFileLuaScript = #"""
local path, line, col = ...
local function canonical(p)
  if not p or p == '' then return '' end
  local abs = vim.fn.fnamemodify(p, ':p')
  local uv = vim.uv or vim.loop
  return (uv and uv.fs_realpath(abs)) or abs
end
local target_real = canonical(path)
local sidebar_fts = {
  ['neo-tree'] = true, ['NvimTree'] = true, ['nerdtree'] = true,
  ['aerial'] = true, ['Outline'] = true, ['trouble'] = true,
  ['qf'] = true, ['undotree'] = true, ['snacks_explorer'] = true,
}
local function is_floating(w)
  local cfg = vim.api.nvim_win_get_config(w)
  return cfg and cfg.relative and cfg.relative ~= ''
end
local function is_normal_editor_win(w)
  if is_floating(w) then return false end
  local b = vim.api.nvim_win_get_buf(w)
  local bt = vim.bo[b].buftype
  local ft = vim.bo[b].filetype
  return bt == '' and not sidebar_fts[ft]
end
local wins = vim.api.nvim_tabpage_list_wins(0)
local chosen = nil
for _, w in ipairs(wins) do
  if not is_floating(w) then
    local b = vim.api.nvim_win_get_buf(w)
    if canonical(vim.api.nvim_buf_get_name(b)) == target_real then
      chosen = w
      break
    end
  end
end
if not chosen then
  local cur = vim.api.nvim_get_current_win()
  if is_normal_editor_win(cur) then
    chosen = cur
  else
    for _, w in ipairs(wins) do
      if is_normal_editor_win(w) then
        chosen = w
        break
      end
    end
  end
end
local mode = vim.api.nvim_get_mode().mode
if mode:sub(1, 1) == 'i' or mode:sub(1, 1) == 't' then
  vim.cmd('stopinsert')
end
if chosen then
  vim.api.nvim_set_current_win(chosen)
else
  for _, w in ipairs(wins) do
    if not is_floating(w) then
      vim.api.nvim_set_current_win(w)
      break
    end
  end
  vim.cmd('vsplit')
end
local cur_buf = vim.api.nvim_get_current_buf()
if canonical(vim.api.nvim_buf_get_name(cur_buf)) ~= target_real then
  local escaped = vim.fn.fnameescape(path)
  if vim.bo[cur_buf].modified and not vim.o.hidden then
    vim.cmd('split ' .. escaped)
  else
    vim.cmd('edit ' .. escaped)
  end
end
if line and line > 0 then
  local max_line = math.max(1, vim.api.nvim_buf_line_count(0))
  local target_line = math.min(line, max_line)
  local line_text = vim.api.nvim_buf_get_lines(0, target_line - 1, target_line, false)[1] or ''
  local target_col = 0
  if col and col > 0 then
    target_col = math.min(math.max(0, col - 1), math.max(0, #line_text - 1))
  end
  vim.api.nvim_win_set_cursor(0, { target_line, target_col })
  pcall(vim.cmd, 'normal! zvzz')
end
return true
"""#

    static func probe(socketPath: String, timeout: TimeInterval = probeTimeout) throws -> NeovimInstanceInfo {
        let connection = try UnixSocketConnection(path: socketPath, timeout: timeout)
        defer { connection.close() }

        let modeResult = try connection.call(method: "nvim_get_mode", params: [])
        let mode = modeResult.mapValue(forKey: "mode")?.stringValue ?? ""
        let blocking = modeResult.mapValue(forKey: "blocking")?.boolValue ?? false
        if blocking {
            return NeovimInstanceInfo(socketPath: socketPath, workingDirectory: "", mode: mode, isBlocking: true)
        }

        let cwdResult = try connection.call(method: "nvim_call_function", params: [.string("getcwd"), .array([])])
        guard let cwd = cwdResult.stringValue else {
            throw NeovimRPCError.invalidResponse
        }
        return NeovimInstanceInfo(socketPath: socketPath, workingDirectory: cwd, mode: mode, isBlocking: false)
    }

    static func openFile(
        socketPath: String,
        path: String,
        line: Int?,
        column: Int?,
        timeout: TimeInterval = openTimeout
    ) throws {
        let connection = try UnixSocketConnection(path: socketPath, timeout: timeout)
        defer { connection.close() }

        let modeResult = try connection.call(method: "nvim_get_mode", params: [])
        let blocking = modeResult.mapValue(forKey: "blocking")?.boolValue ?? false
        guard !blocking else {
            throw NeovimRPCError.blockedInPrompt
        }

        let args: [MsgPackValue] = [
            .string(path),
            .int(Int64(line ?? 0)),
            .int(Int64(column ?? 0)),
        ]
        let result = try connection.call(
            method: "nvim_exec_lua",
            params: [.string(openFileLuaScript), .array(args)]
        )
        guard result.boolValue == true else {
            throw NeovimRPCError.invalidResponse
        }
    }

    /// Evaluates a Lua expression on the given Neovim socket (primarily for tests/diagnostics).
    static func evalLua(
        socketPath: String,
        code: String,
        args: [MsgPackValue] = [],
        timeout: TimeInterval = openTimeout
    ) throws -> MsgPackValue {
        let connection = try UnixSocketConnection(path: socketPath, timeout: timeout)
        defer { connection.close() }
        return try connection.call(method: "nvim_exec_lua", params: [.string(code), .array(args)])
    }
}

private final class UnixSocketConnection {
    private var fd: Int32
    private var nextMessageID: UInt64 = 1
    private var readBuffer = Data()
    private let deadline: TimeInterval

    init(path: String, timeout: TimeInterval) throws {
        guard !path.isEmpty, path.hasPrefix("/") else {
            throw NeovimRPCError.invalidSocketPath
        }
        let pathBytes = Array(path.utf8)
        var address = sockaddr_un()
        let maxLen = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < maxLen else {
            throw NeovimRPCError.invalidSocketPath
        }

        let socketFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else {
            throw NeovimRPCError.socketCreationFailed
        }
        self.fd = socketFD
        self.deadline = ProcessInfo.processInfo.systemUptime + timeout

        var noSigPipe: Int32 = 1
        _ = setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(socketFD, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(socketFD, F_SETFL, flags | O_NONBLOCK)
        }

        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectResult = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(socketFD, sockPtr, addrLen)
            }
        }

        if connectResult != 0 {
            let err = errno
            if err != EINPROGRESS {
                close()
                throw NeovimRPCError.connectFailed(err)
            }
            do {
                try waitReady(events: Int16(POLLOUT))
            } catch {
                close()
                throw error
            }
            var socketError: Int32 = 0
            var errLen = socklen_t(MemoryLayout<Int32>.size)
            if getsockopt(socketFD, SOL_SOCKET, SO_ERROR, &socketError, &errLen) != 0 || socketError != 0 {
                close()
                throw NeovimRPCError.connectFailed(socketError)
            }
        }
    }

    deinit {
        close()
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    func call(method: String, params: [MsgPackValue]) throws -> MsgPackValue {
        let messageID = nextMessageID
        nextMessageID += 1

        let request = MsgPackValue.array([
            .uint(0),
            .uint(messageID),
            .string(method),
            .array(params),
        ])
        try writeAll(MsgPackCodec.encode(request))

        // Read messages until we receive our matching response [1, msgid, error, result].
        while true {
            let message = try readNextMessage()
            guard let items = message.arrayValue, items.count >= 1,
                  let kind = items[0].intValue else {
                throw NeovimRPCError.invalidResponse
            }
            // Ignore asynchronous notifications [2, method, params] if any arrive.
            if kind == 2 {
                continue
            }
            guard kind == 1, items.count == 4,
                  let responseID = items[1].intValue, UInt64(responseID) == messageID else {
                continue
            }
            if items[2] != .nil {
                throw NeovimRPCError.remoteError(describeError(items[2]))
            }
            return items[3]
        }
    }

    private func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                try waitReady(events: Int16(POLLOUT))
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 {
                    let err = errno
                    if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                    throw NeovimRPCError.ioFailed(err)
                } else {
                    throw NeovimRPCError.ioFailed(EPIPE)
                }
            }
        }
    }

    private func readNextMessage() throws -> MsgPackValue {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if !readBuffer.isEmpty {
                var offset = 0
                do {
                    let value = try MsgPackCodec.decodeOne(from: readBuffer, offset: &offset)
                    readBuffer.removeSubrange(0..<offset)
                    return value
                } catch MsgPackError.truncated {
                    // Need more bytes from the socket.
                }
            }
            try waitReady(events: Int16(POLLIN))
            let n = chunk.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.read(fd, base, ptr.count)
            }
            if n > 0 {
                readBuffer.append(contentsOf: chunk[0..<n])
            } else if n == 0 {
                throw NeovimRPCError.invalidResponse
            } else {
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                throw NeovimRPCError.ioFailed(err)
            }
        }
    }

    private func waitReady(events: Int16) throws {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw NeovimRPCError.timeout }
            let timeoutMs = Int32(max(1, min(Int(ceil(remaining * 1000)), 60_000)))
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let result = Darwin.poll(&pfd, 1, timeoutMs)
            if result > 0 {
                if (pfd.revents & Int16(POLLNVAL)) != 0 {
                    throw NeovimRPCError.ioFailed(EBADF)
                }
                return
            } else if result == 0 {
                throw NeovimRPCError.timeout
            } else {
                let err = errno
                if err == EINTR { continue }
                throw NeovimRPCError.ioFailed(err)
            }
        }
    }

    private func describeError(_ error: MsgPackValue) -> String {
        switch error {
        case let .string(text): return text
        case let .array(items): return items.compactMap(\.stringValue).joined(separator: ": ")
        default: return String(describing: error)
        }
    }
}
