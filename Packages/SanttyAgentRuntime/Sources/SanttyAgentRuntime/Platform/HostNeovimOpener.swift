import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Cross-platform (macOS + Linux/musl) Neovim MsgPack-RPC opener executed directly on the
/// daemon host so remote Linux workspaces can open clicked file links in a running remote
/// Neovim instance without touching the client's local filesystem or process table.
public enum HostNeovimOpener {
    public struct InstanceInfo: Sendable, Equatable {
        public let socketPath: String
        public let pid: Int32?
        public let workingDirectory: String
        public let isBlocking: Bool

        public init(socketPath: String, pid: Int32?, workingDirectory: String, isBlocking: Bool) {
            self.socketPath = socketPath
            self.pid = pid
            self.workingDirectory = workingDirectory
            self.isBlocking = isBlocking
        }
    }

    public static let probeTimeout: TimeInterval = 0.25
    public static let openTimeout: TimeInterval = 0.80

    private static let openFileLuaScript = #"""
local path, line, col = ...
local function canonical(p)
  if not p or p == '' then return '' end
  return vim.fn.resolve(vim.fn.fnamemodify(p, ':p'))
end
local function is_floating(win)
  local cfg = vim.api.nvim_win_get_config(win)
  return cfg and cfg.relative ~= nil and cfg.relative ~= ''
end
local function is_normal_editor_win(win)
  if is_floating(win) then return false end
  local buf = vim.api.nvim_win_get_buf(win)
  return vim.bo[buf].buftype == ''
end
local target_real = canonical(path)
local wins = vim.api.nvim_tabpage_list_wins(0)
local chosen = nil
for _, w in ipairs(wins) do
  if not is_floating(w) then
    local buf = vim.api.nvim_win_get_buf(w)
    if canonical(vim.api.nvim_buf_get_name(buf)) == target_real then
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

    /// Discovers Neovim sockets on the current host, ranks the best non-blocking match for
    /// `resolvedPath`, and opens the file at optional `line`/`column`.
    public static func openFile(
        resolvedPath: String,
        line: Int?,
        column: Int?,
        preferredPIDs: [Int32] = [],
        socketCandidatesOverride: [String]? = nil
    ) -> AgentNeovimOpenResult {
        let sockets = socketCandidatesOverride ?? discoverHostSockets()
        guard !sockets.isEmpty else {
            return AgentNeovimOpenResult(opened: false, resolvedPath: resolvedPath)
        }

        let canonicalTarget = PlatformPOSIX.resolveRealpath(resolvedPath) ?? resolvedPath
        let preferredOrder = Dictionary(
            preferredPIDs.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )

        struct Candidate {
            let info: InstanceInfo
            let preferredRank: Int?
            let matchedPreferredPID: Int32?
            let cwdDepth: Int
            let originalIndex: Int
        }

        var candidates: [Candidate] = []
        for (idx, socket) in sockets.enumerated() {
            guard let info = try? probe(socketPath: socket), !info.isBlocking else {
                continue
            }
            let (prefRank, matchedPID) = matchPreferredPID(
                nvimPID: info.pid,
                preferredOrder: preferredOrder
            )
            let depth = ancestorMatchDepth(cwd: info.workingDirectory, targetPath: canonicalTarget)
            candidates.append(Candidate(
                info: info,
                preferredRank: prefRank,
                matchedPreferredPID: matchedPID,
                cwdDepth: depth,
                originalIndex: idx
            ))
        }

        candidates.sort { lhs, rhs in
            // 1. Prefer Neovim instances belonging to a pane in the user's current tab.
            let lhsInTab = lhs.preferredRank != nil
            let rhsInTab = rhs.preferredRank != nil
            if lhsInTab != rhsInTab { return lhsInTab }
            // 2. Deepest ancestor CWD match for the target file path.
            if lhs.cwdDepth != rhs.cwdDepth { return lhs.cwdDepth > rhs.cwdDepth }
            // 3. Tab focus/layout order among preferred panes.
            if let a = lhs.preferredRank, let b = rhs.preferredRank, a != b {
                return a < b
            }
            return lhs.originalIndex < rhs.originalIndex
        }

        for candidate in candidates {
            do {
                try sendOpenFile(
                    socketPath: candidate.info.socketPath,
                    path: resolvedPath,
                    line: line,
                    column: column
                )
                return AgentNeovimOpenResult(
                    opened: true,
                    resolvedPath: resolvedPath,
                    socketPath: candidate.info.socketPath,
                    pid: candidate.info.pid,
                    matchedPreferredPID: candidate.matchedPreferredPID,
                    workingDirectory: candidate.info.workingDirectory
                )
            } catch {
                continue
            }
        }

        return AgentNeovimOpenResult(opened: false, resolvedPath: resolvedPath)
    }

    // MARK: - Socket Discovery & PID Matching

    public static func discoverHostSockets(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let fm = FileManager.default
        var results: [String] = []
        var seen = Set<String>()

        func appendIfSocket(_ path: String) {
            guard !path.isEmpty, seen.insert(path).inserted else { return }
            var st = stat()
            guard stat(path, &st) == 0 else { return }
            if (st.st_mode & S_IFMT) == S_IFSOCK {
                results.append(path)
            }
        }

        // Explicit env sockets first.
        for key in ["NVIM", "NVIM_LISTEN_ADDRESS"] {
            if let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               value.hasPrefix("/")
            {
                appendIfSocket(value)
            }
        }

        var searchDirs: [String] = []
        if let xdgRuntime = environment["XDG_RUNTIME_DIR"], !xdgRuntime.isEmpty {
            searchDirs.append(xdgRuntime)
        }
        #if os(Linux)
        let uid = getuid()
        searchDirs.append("/run/user/\(uid)")
        #endif
        if let tmpDir = environment["TMPDIR"], !tmpDir.isEmpty {
            searchDirs.append(tmpDir)
        }
        searchDirs.append("/tmp")

        let username = environment["USER"] ?? NSUserName()
        if !username.isEmpty {
            searchDirs.append("/tmp/nvim.\(username)")
        }

        var scannedDirs = Set<String>()
        for dir in searchDirs {
            guard scannedDirs.insert(dir).inserted else { continue }
            guard let children = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in children where name.hasPrefix("nvim") {
                let childPath = (dir as NSString).appendingPathComponent(name)
                appendIfSocket(childPath)
                // Also scan one level down (e.g. /tmp/nvim.<user>/<rand>/nvim.<pid>.0 or TMPDIR/nvim.<user>/...).
                if let nested = try? fm.contentsOfDirectory(atPath: childPath) {
                    for inner in nested {
                        let innerPath = (childPath as NSString).appendingPathComponent(inner)
                        appendIfSocket(innerPath)
                        if let deep = try? fm.contentsOfDirectory(atPath: innerPath) {
                            for leaf in deep where leaf.hasPrefix("nvim") {
                                appendIfSocket((innerPath as NSString).appendingPathComponent(leaf))
                            }
                        }
                    }
                }
            }
        }

        return results
    }

    public static func parsePIDFromSocketPath(_ socketPath: String) -> Int32? {
        let name = (socketPath as NSString).lastPathComponent
        // Standard Neovim socket naming: `nvim.<pid>.<counter>`
        guard name.hasPrefix("nvim.") else { return nil }
        let parts = name.split(separator: ".")
        guard parts.count >= 2, let pid = Int32(parts[1]), pid > 0 else { return nil }
        return pid
    }

    private static func matchPreferredPID(
        nvimPID: Int32?,
        preferredOrder: [Int32: Int]
    ) -> (rank: Int?, matchedPID: Int32?) {
        guard let nvimPID, !preferredOrder.isEmpty else { return (nil, nil) }
        if let exactRank = preferredOrder[nvimPID] {
            return (exactRank, nvimPID)
        }
        #if os(Linux)
        // Walk up /proc/<pid>/stat ppid chain (up to 5 hops) so a shell PID from a remote
        // terminal pane matches a child `nvim` launched inside it.
        var current = nvimPID
        for _ in 0..<5 {
            guard let parent = linuxParentPID(of: current), parent > 1, parent != current else {
                break
            }
            if let rank = preferredOrder[parent] {
                return (rank, parent)
            }
            current = parent
        }
        #endif
        return (nil, nil)
    }

    #if os(Linux)
    private static func linuxParentPID(of pid: Int32) -> Int32? {
        guard let text = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let closeParen = text.lastIndex(of: ")")
        else { return nil }
        let tail = text[text.index(after: closeParen)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ")
        // Fields after `)`: [0]=state, [1]=ppid
        guard tail.count >= 2, let ppid = Int32(tail[1]), ppid > 0 else { return nil }
        return ppid
    }
    #endif

    public static func ancestorMatchDepth(cwd: String, targetPath: String) -> Int {
        guard !cwd.isEmpty, !targetPath.isEmpty else { return 0 }
        let canonicalCWD = PlatformPOSIX.resolveRealpath(cwd) ?? cwd
        let canonicalTarget = PlatformPOSIX.resolveRealpath(targetPath) ?? targetPath
        if canonicalCWD == "/" {
            return canonicalTarget.hasPrefix("/") ? 1 : 0
        }
        let normalizedCWD = canonicalCWD.hasSuffix("/") ? String(canonicalCWD.dropLast()) : canonicalCWD
        if canonicalTarget == normalizedCWD || canonicalTarget.hasPrefix(normalizedCWD + "/") {
            return normalizedCWD.split(separator: "/").count + 1
        }
        return 0
    }

    // MARK: - MsgPack-RPC Client

    public static func probe(socketPath: String, timeout: TimeInterval = probeTimeout) throws -> InstanceInfo {
        let conn = try HostNeovimSocketConnection(path: socketPath, timeout: timeout)
        defer { conn.close() }

        let modeResult = try conn.call(method: "nvim_get_mode", params: [])
        let blocking = modeResult.mapValue(forKey: "blocking")?.boolValue ?? false
        let socketPID = parsePIDFromSocketPath(socketPath)
        if blocking {
            return InstanceInfo(socketPath: socketPath, pid: socketPID, workingDirectory: "", isBlocking: true)
        }

        let cwdResult = try conn.call(method: "nvim_call_function", params: [.string("getcwd"), .array([])])
        guard let cwd = cwdResult.stringValue else {
            throw HostNeovimRPCError.invalidResponse
        }
        let resolvedPID: Int32?
        if let socketPID {
            resolvedPID = socketPID
        } else if let pidResult = try? conn.call(method: "nvim_call_function", params: [.string("getpid"), .array([])]),
                  let rawPID = pidResult.intValue, rawPID > 0, rawPID <= Int64(Int32.max)
        {
            resolvedPID = Int32(rawPID)
        } else {
            resolvedPID = nil
        }
        return InstanceInfo(socketPath: socketPath, pid: resolvedPID, workingDirectory: cwd, isBlocking: false)
    }

    public static func sendOpenFile(
        socketPath: String,
        path: String,
        line: Int?,
        column: Int?,
        timeout: TimeInterval = openTimeout
    ) throws {
        let conn = try HostNeovimSocketConnection(path: socketPath, timeout: timeout)
        defer { conn.close() }

        let modeResult = try conn.call(method: "nvim_get_mode", params: [])
        let blocking = modeResult.mapValue(forKey: "blocking")?.boolValue ?? false
        guard !blocking else {
            throw HostNeovimRPCError.blockedInPrompt
        }

        let args: [HostMsgPackValue] = [
            .string(path),
            .int(Int64(line ?? 0)),
            .int(Int64(column ?? 0)),
        ]
        let result = try conn.call(
            method: "nvim_exec_lua",
            params: [.string(openFileLuaScript), .array(args)]
        )
        guard result.boolValue == true else {
            throw HostNeovimRPCError.invalidResponse
        }
    }
}

// MARK: - Minimal Cross-Platform MsgPack Codec & Socket Connection

private enum HostNeovimRPCError: Error {
    case invalidSocketPath
    case socketCreationFailed
    case connectFailed(Int32)
    case timedOut
    case closed
    case protocolError
    case invalidResponse
    case blockedInPrompt
    case remoteError
}

private enum HostMsgPackValue: Sendable, Equatable {
    case `nil`
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case binary(Data)
    case array([HostMsgPackValue])
    case map([(HostMsgPackValue, HostMsgPackValue)])
    case ext(Int8, Data)

    static func == (lhs: HostMsgPackValue, rhs: HostMsgPackValue) -> Bool {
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
        if case let .string(v) = self { return v }
        return nil
    }

    var boolValue: Bool? {
        if case let .bool(v) = self { return v }
        return nil
    }

    var intValue: Int64? {
        switch self {
        case let .int(v): return v
        case let .uint(v) where v <= UInt64(Int64.max): return Int64(v)
        default: return nil
        }
    }

    var arrayValue: [HostMsgPackValue]? {
        if case let .array(v) = self { return v }
        return nil
    }

    func mapValue(forKey key: String) -> HostMsgPackValue? {
        guard case let .map(entries) = self else { return nil }
        return entries.first(where: { $0.0.stringValue == key })?.1
    }
}

private enum HostMsgPackError: Error {
    case truncated
    case invalidFormat
    case invalidUTF8
    case payloadTooLarge
}

private enum HostMsgPackCodec {
    private static let maxDecodeBytes = 4 * 1024 * 1024

    static func encode(_ value: HostMsgPackValue) -> Data {
        var out = Data()
        encode(value, into: &out)
        return out
    }

    private static func encode(_ value: HostMsgPackValue, into out: inout Data) {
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

    static func decodeOne(from data: Data, offset: inout Int) throws -> HostMsgPackValue {
        guard offset < data.count else { throw HostMsgPackError.truncated }
        let byte = data[offset]
        offset += 1

        switch byte {
        case 0x00...0x7F: return .uint(UInt64(byte))
        case 0x80...0x8F: return try decodeMap(count: Int(byte & 0x0F), from: data, offset: &offset)
        case 0x90...0x9F: return try decodeArray(count: Int(byte & 0x0F), from: data, offset: &offset)
        case 0xA0...0xBF: return try decodeString(length: Int(byte & 0x1F), from: data, offset: &offset)
        case 0xC0: return .nil
        case 0xC2: return .bool(false)
        case 0xC3: return .bool(true)
        case 0xC4: return .binary(try readSlice(length: Int(try readUInt8(from: data, offset: &offset)), from: data, offset: &offset))
        case 0xC5: return .binary(try readSlice(length: Int(try readUInt16(from: data, offset: &offset)), from: data, offset: &offset))
        case 0xC6: return .binary(try readSlice(length: Int(try readUInt32(from: data, offset: &offset)), from: data, offset: &offset))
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
            return .double(Double(Float(bitPattern: try readUInt32(from: data, offset: &offset))))
        case 0xCB:
            return .double(Double(bitPattern: try readUInt64(from: data, offset: &offset)))
        case 0xCC: return .uint(UInt64(try readUInt8(from: data, offset: &offset)))
        case 0xCD: return .uint(UInt64(try readUInt16(from: data, offset: &offset)))
        case 0xCE: return .uint(UInt64(try readUInt32(from: data, offset: &offset)))
        case 0xCF: return .uint(try readUInt64(from: data, offset: &offset))
        case 0xD0: return .int(Int64(Int8(bitPattern: try readUInt8(from: data, offset: &offset))))
        case 0xD1: return .int(Int64(Int16(bitPattern: try readUInt16(from: data, offset: &offset))))
        case 0xD2: return .int(Int64(Int32(bitPattern: try readUInt32(from: data, offset: &offset))))
        case 0xD3: return .int(Int64(bitPattern: try readUInt64(from: data, offset: &offset)))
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
        case 0xD9: return try decodeString(length: Int(try readUInt8(from: data, offset: &offset)), from: data, offset: &offset)
        case 0xDA: return try decodeString(length: Int(try readUInt16(from: data, offset: &offset)), from: data, offset: &offset)
        case 0xDB: return try decodeString(length: Int(try readUInt32(from: data, offset: &offset)), from: data, offset: &offset)
        case 0xDC: return try decodeArray(count: Int(try readUInt16(from: data, offset: &offset)), from: data, offset: &offset)
        case 0xDD: return try decodeArray(count: Int(try readUInt32(from: data, offset: &offset)), from: data, offset: &offset)
        case 0xDE: return try decodeMap(count: Int(try readUInt16(from: data, offset: &offset)), from: data, offset: &offset)
        case 0xDF: return try decodeMap(count: Int(try readUInt32(from: data, offset: &offset)), from: data, offset: &offset)
        case 0xE0...0xFF: return .int(Int64(Int8(bitPattern: byte)))
        default: throw HostMsgPackError.invalidFormat
        }
    }

    private static func decodeString(length: Int, from data: Data, offset: inout Int) throws -> HostMsgPackValue {
        let slice = try readSlice(length: length, from: data, offset: &offset)
        guard let str = String(data: slice, encoding: .utf8) else { throw HostMsgPackError.invalidUTF8 }
        return .string(str)
    }

    private static func decodeArray(count: Int, from data: Data, offset: inout Int) throws -> HostMsgPackValue {
        guard count >= 0, count <= maxDecodeBytes else { throw HostMsgPackError.payloadTooLarge }
        var items: [HostMsgPackValue] = []
        items.reserveCapacity(min(count, 64))
        for _ in 0..<count {
            items.append(try decodeOne(from: data, offset: &offset))
        }
        return .array(items)
    }

    private static func decodeMap(count: Int, from data: Data, offset: inout Int) throws -> HostMsgPackValue {
        guard count >= 0, count <= maxDecodeBytes else { throw HostMsgPackError.payloadTooLarge }
        var entries: [(HostMsgPackValue, HostMsgPackValue)] = []
        entries.reserveCapacity(min(count, 32))
        for _ in 0..<count {
            let k = try decodeOne(from: data, offset: &offset)
            let v = try decodeOne(from: data, offset: &offset)
            entries.append((k, v))
        }
        return .map(entries)
    }

    private static func readSlice(length: Int, from data: Data, offset: inout Int) throws -> Data {
        guard length >= 0, length <= maxDecodeBytes else { throw HostMsgPackError.payloadTooLarge }
        guard offset + length <= data.count else { throw HostMsgPackError.truncated }
        let slice = data.subdata(in: offset..<(offset + length))
        offset += length
        return slice
    }

    private static func readUInt8(from data: Data, offset: inout Int) throws -> UInt8 {
        guard offset + 1 <= data.count else { throw HostMsgPackError.truncated }
        let v = data[offset]
        offset += 1
        return v
    }

    private static func readUInt16(from data: Data, offset: inout Int) throws -> UInt16 {
        guard offset + 2 <= data.count else { throw HostMsgPackError.truncated }
        let v = (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
        offset += 2
        return v
    }

    private static func readUInt32(from data: Data, offset: inout Int) throws -> UInt32 {
        guard offset + 4 <= data.count else { throw HostMsgPackError.truncated }
        var v: UInt32 = 0
        for i in 0..<4 { v = (v << 8) | UInt32(data[offset + i]) }
        offset += 4
        return v
    }

    private static func readUInt64(from data: Data, offset: inout Int) throws -> UInt64 {
        guard offset + 8 <= data.count else { throw HostMsgPackError.truncated }
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(data[offset + i]) }
        offset += 8
        return v
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to out: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
    }
}

private final class HostNeovimSocketConnection {
    private var fd: Int32
    private var nextMessageID: UInt64 = 1
    private var readBuffer = Data()
    private let deadline: TimeInterval

    private static var streamSocketType: Int32 {
        #if canImport(Glibc)
        return Int32(SOCK_STREAM.rawValue)
        #else
        return SOCK_STREAM
        #endif
    }

    init(path: String, timeout: TimeInterval) throws {
        guard !path.isEmpty, path.hasPrefix("/") else {
            throw HostNeovimRPCError.invalidSocketPath
        }
        let pathBytes = Array(path.utf8)
        var address = sockaddr_un()
        let maxLen = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < maxLen else {
            throw HostNeovimRPCError.invalidSocketPath
        }

        let socketFD = socket(AF_UNIX, Self.streamSocketType, 0)
        guard socketFD >= 0 else {
            throw HostNeovimRPCError.socketCreationFailed
        }
        self.fd = socketFD
        self.deadline = ProcessInfo.processInfo.systemUptime + timeout

        UnixSocketSupport.configureSocket(socketFD)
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
                connect(socketFD, sockPtr, addrLen)
            }
        }

        if connectResult != 0 {
            let err = PlatformPOSIX.currentErrno()
            if err != EINPROGRESS {
                close()
                throw HostNeovimRPCError.connectFailed(err)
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
                throw HostNeovimRPCError.connectFailed(socketError)
            }
        }
    }

    deinit {
        close()
    }

    func close() {
        if fd >= 0 {
            _ = PlatformPOSIX.close(fd: fd)
            fd = -1
        }
    }

    func call(method: String, params: [HostMsgPackValue]) throws -> HostMsgPackValue {
        let messageID = nextMessageID
        nextMessageID += 1

        let request = HostMsgPackValue.array([
            .uint(0),
            .uint(messageID),
            .string(method),
            .array(params),
        ])
        try writeAll(HostMsgPackCodec.encode(request))

        while true {
            let message = try readNextMessage()
            guard let array = message.arrayValue, array.count >= 4 else {
                continue
            }
            guard array[0].intValue == 1 else {
                continue // Ignore notifications/requests
            }
            guard let respID = array[1].intValue, UInt64(max(0, respID)) == messageID else {
                continue
            }
            if array[2] != .nil {
                throw HostNeovimRPCError.remoteError
            }
            return array[3]
        }
    }

    private func writeAll(_ data: Data) throws {
        var sent = 0
        let total = data.count
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while sent < total {
                let written = PlatformPOSIX.write(fd: fd, buffer: base.advanced(by: sent), count: total - sent)
                if written > 0 {
                    sent += written
                } else if written < 0 {
                    let err = PlatformPOSIX.currentErrno()
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        try waitReady(events: Int16(POLLOUT))
                        continue
                    }
                    throw HostNeovimRPCError.closed
                } else {
                    throw HostNeovimRPCError.closed
                }
            }
        }
    }

    private func readNextMessage() throws -> HostMsgPackValue {
        while true {
            var offset = 0
            do {
                let value = try HostMsgPackCodec.decodeOne(from: readBuffer, offset: &offset)
                readBuffer.removeSubrange(0..<offset)
                return value
            } catch HostMsgPackError.truncated {
                try readMoreBytes()
            } catch {
                throw HostNeovimRPCError.protocolError
            }
        }
    }

    private func readMoreBytes() throws {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return PlatformPOSIX.read(fd: fd, buffer: base, count: raw.count)
            }
            if count > 0 {
                readBuffer.append(contentsOf: chunk[0..<count])
                return
            } else if count == 0 {
                throw HostNeovimRPCError.closed
            } else {
                let err = PlatformPOSIX.currentErrno()
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    try waitReady(events: Int16(POLLIN))
                    continue
                }
                throw HostNeovimRPCError.closed
            }
        }
    }

    private func waitReady(events: Int16) throws {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else {
            throw HostNeovimRPCError.timedOut
        }
        let timeoutMs = max(1, Int32(ceil(remaining * 1000)))
        var pfd = pollfd(fd: fd, events: events, revents: 0)
        while true {
            let rc = poll(&pfd, 1, timeoutMs)
            if rc > 0 {
                return
            } else if rc == 0 {
                throw HostNeovimRPCError.timedOut
            } else {
                let err = PlatformPOSIX.currentErrno()
                if err == EINTR { continue }
                throw HostNeovimRPCError.closed
            }
        }
    }
}
