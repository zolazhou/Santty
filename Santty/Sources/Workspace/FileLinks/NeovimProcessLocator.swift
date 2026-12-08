import Darwin
import Foundation

/// Snapshot of a local terminal pane's process & layout metadata used to locate
/// a running Neovim instance without touching MainActor state off-thread.
/// Remote terminal panes must never construct a `NeovimPaneProcessHint`.
struct NeovimPaneProcessHint: Sendable, Equatable {
    let paneID: PaneID
    let shellPID: Int32?
    let foregroundPGID: Int32?
    let foregroundPID: Int32?
    let workingDirectory: String?
    let isTiled: Bool
    let focusRecency: Int?
    let traversalIndex: Int
}

/// Discovers listening Unix-domain RPC sockets belonging to live local Neovim
/// processes inside a Santty terminal pane using Darwin `libproc` syscalls.
/// Never spawns subprocesses and never inspects remote PIDs.
enum NeovimProcessLocator {
    private static let maxTreeDepth = 8
    private static let maxVisitedPIDs = 256
    private static let maxListPIDs = 4096

    static func discoverSockets(for hint: NeovimPaneProcessHint) -> [String] {
        let foregroundRoots = collectForegroundRootPIDs(for: hint)
        guard !foregroundRoots.isEmpty else { return [] }

        // Walk all descendants of the foreground processes ignoring PGID so
        // `nvim --embed` (which Neovim spawns as a child, potentially in its own
        // session/process group) is always discovered.
        let subtree = collectDescendants(startingFrom: foregroundRoots)
        let nvimPIDs = subtree
            .filter { isLiveNeovimProcess($0.pid) }
            .sorted { lhs, rhs in
                // Prefer deeper child processes first (`nvim --embed` server owns the listening socket).
                if lhs.depth != rhs.depth { return lhs.depth > rhs.depth }
                return lhs.pid > rhs.pid
            }
            .map(\.pid)

        guard !nvimPIDs.isEmpty else { return [] }

        var listeningSockets: [String] = []
        var connectedPeerSockets: [String] = []
        var seenListening = Set<String>()
        var seenConnected = Set<String>()

        for pid in nvimPIDs {
            let discovered = unixStreamSockets(for: pid)
            for path in discovered.listening where seenListening.insert(path).inserted {
                listeningSockets.append(path)
            }
            for path in discovered.connectedPeers where seenConnected.insert(path).inserted {
                connectedPeerSockets.append(path)
            }
        }

        if !listeningSockets.isEmpty {
            return listeningSockets
        }
        // Secondary fallback for `nvim --remote-ui --server <sock>` where the TUI
        // connects to an external Neovim server socket rather than spawning `--embed`.
        return connectedPeerSockets
    }

    private static func collectForegroundRootPIDs(for hint: NeovimPaneProcessHint) -> [Int32] {
        var roots: [Int32] = []
        var seen = Set<Int32>()

        func append(_ pid: Int32) {
            guard pid > 0, seen.insert(pid).inserted else { return }
            roots.append(pid)
        }

        if let fgPID = hint.foregroundPID {
            append(fgPID)
        }
        if let fgPGID = hint.foregroundPGID, fgPGID > 0 {
            append(fgPGID)
            for pid in processGroupPIDs(for: fgPGID) {
                append(pid)
            }
            // Fallback walk from shellPID matching fgPGID if proc_listpgrppids returned empty.
            if let shellPID = hint.shellPID, shellPID > 0 {
                for entry in collectDescendants(startingFrom: [shellPID]) {
                    if let info = bsdInfo(for: entry.pid), Int32(info.pbi_pgid) == fgPGID {
                        append(entry.pid)
                    }
                }
            }
        }
        return roots
    }

    private struct VisitedPID {
        let pid: Int32
        let depth: Int
    }

    private static func collectDescendants(startingFrom roots: [Int32]) -> [VisitedPID] {
        var visited = Set<Int32>()
        var result: [VisitedPID] = []
        var queue: [VisitedPID] = []

        for root in roots where root > 0 && visited.insert(root).inserted {
            queue.append(VisitedPID(pid: root, depth: 0))
        }

        var cursor = 0
        while cursor < queue.count, result.count < maxVisitedPIDs {
            let current = queue[cursor]
            cursor += 1
            result.append(current)
            guard current.depth < maxTreeDepth else { continue }
            for child in childPIDs(of: current.pid) where visited.insert(child).inserted {
                if queue.count >= maxVisitedPIDs { break }
                queue.append(VisitedPID(pid: child, depth: current.depth + 1))
            }
        }
        return result
    }

    private static func processGroupPIDs(for pgid: Int32) -> [Int32] {
        guard pgid > 0 else { return [] }
        let estimate = proc_listpgrppids(pgid, nil, 0)
        guard estimate > 0 else { return [] }
        let capacity = min(maxListPIDs, Int(estimate) + 16)
        var buffer = [pid_t](repeating: 0, count: capacity)
        let count = proc_listpgrppids(pgid, &buffer, Int32(capacity * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return [] }
        return buffer.prefix(Int(count)).filter { $0 > 0 }
    }

    private static func childPIDs(of pid: Int32) -> [Int32] {
        guard pid > 0 else { return [] }
        let estimate = proc_listchildpids(pid, nil, 0)
        guard estimate > 0 else { return [] }
        let capacity = min(maxListPIDs, Int(estimate) + 16)
        var buffer = [pid_t](repeating: 0, count: capacity)
        let count = proc_listchildpids(pid, &buffer, Int32(capacity * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return [] }
        return buffer.prefix(Int(count)).filter { $0 > 0 }
    }

    private static func bsdInfo(for pid: Int32) -> proc_bsdinfo? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return nil
        }
        return info
    }

    private static func isLiveNeovimProcess(_ pid: Int32) -> Bool {
        guard let info = bsdInfo(for: pid) else { return false }
        // Exclude stopped (Ctrl-Z / SIGTSTP) or zombie processes so RPC never blocks.
        if info.pbi_status == UInt32(SSTOP) || info.pbi_status == UInt32(SZOMB) {
            return false
        }
        guard let name = executableName(for: pid) else { return false }
        return name == "nvim"
    }

    private static func executableName(for pid: Int32) -> String? {
        // proc_pidpath returns the full executable path (up to 4 * MAXPATHLEN = 4096 bytes).
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        if pathLen > 0 {
            let fullPath = pathBuffer.withUnsafeBufferPointer { ptr -> String in
                guard let base = ptr.baseAddress else { return "" }
                return String(cString: base)
            }
            let baseName = (fullPath as NSString).lastPathComponent.lowercased()
            if !baseName.isEmpty {
                return baseName
            }
        }
        var nameBuffer = [CChar](repeating: 0, count: Int(MAXCOMLEN) + 1)
        let nameLen = proc_name(pid, &nameBuffer, UInt32(nameBuffer.count))
        guard nameLen > 0 else { return nil }
        let shortName = nameBuffer.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }.lowercased()
        return shortName.isEmpty ? nil : shortName
    }

    private struct DiscoveredUnixSockets {
        let listening: [String]
        let connectedPeers: [String]
    }

    private static func unixStreamSockets(for pid: Int32) -> DiscoveredUnixSockets {
        let requiredBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard requiredBytes > 0 else { return .init(listening: [], connectedPeers: []) }

        let stride = MemoryLayout<proc_fdinfo>.stride
        let count = Int(requiredBytes) / stride + 16
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let actualBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(count * stride))
        guard actualBytes > 0 else { return .init(listening: [], connectedPeers: []) }

        let fdCount = Int(actualBytes) / stride
        let socketInfoSize = Int32(MemoryLayout<socket_fdinfo>.size)
        var listening: [String] = []
        var connectedPeers: [String] = []

        for index in 0..<fdCount {
            let fd = fds[index]
            guard fd.proc_fdtype == PROX_FDTYPE_SOCKET else { continue }
            var socketInfo = socket_fdinfo()
            let result = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socketInfo, socketInfoSize)
            guard result == socketInfoSize else { continue }

            let psi = socketInfo.psi
            guard psi.soi_family == AF_UNIX,
                  psi.soi_type == SOCK_STREAM,
                  psi.soi_kind == Int32(SOCKINFO_UN) else {
                continue
            }

            let isListening = (Int32(psi.soi_options) & SO_ACCEPTCONN) != 0
            if isListening {
                let boundPath = extractSunPath(psi.soi_proto.pri_un.unsi_addr.ua_sun.sun_path)
                if boundPath.hasPrefix("/") {
                    listening.append(boundPath)
                }
            } else {
                let peerPath = extractSunPath(psi.soi_proto.pri_un.unsi_caddr.ua_sun.sun_path)
                if peerPath.hasPrefix("/") {
                    connectedPeers.append(peerPath)
                }
            }
        }

        return DiscoveredUnixSockets(listening: listening, connectedPeers: connectedPeers)
    }

    private static func extractSunPath<T>(_ sunPath: T) -> String {
        withUnsafeBytes(of: sunPath) { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let slice = bytes.prefix { $0 != 0 }
            return String(bytes: slice, encoding: .utf8) ?? ""
        }
    }
}
