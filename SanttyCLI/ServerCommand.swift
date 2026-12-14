import Darwin
import Foundation

enum ServerCommand {
    /// Keep explicit control sockets from older CLI clients working. An inherited GUI
    /// socket alone must never redirect a local daemon read to a different host.
    static func targetsApp(_ arguments: [String]) -> Bool {
        if arguments.contains("--app") { return true }
        guard let flag = arguments.firstIndex(of: "--socket"), flag + 1 < arguments.count else { return false }
        let socket = URL(fileURLWithPath: arguments[flag + 1])
        return socket.deletingLastPathComponent().resolvingSymlinksInPath().path
            == CLITransport.directory.resolvingSymlinksInPath().path
            && socket.pathExtension == "sock" && Int32(socket.deletingPathExtension().lastPathComponent) != nil
    }

    static func exec(dropping count: Int) -> Never {
        guard let executable = Bundle.main.executableURL else {
            fail("Unable to locate the running santty executable.", status: 126)
        }
        let path = executable.resolvingSymlinksInPath().deletingLastPathComponent()
            .appendingPathComponent("santtyd").path
        setenv("SANTTYD_CLI_NAME", "santty server", 1)

        // Preserve the original argument bytes and terminating nil. The daemon uses
        // argv[0] to relaunch itself, so give it its own absolute executable path.
        var argv = Array(UnsafeBufferPointer(
            start: CommandLine.unsafeArgv.advanced(by: count),
            count: Int(CommandLine.argc) - count + 1
        ))
        let code = path.withCString { executable in
            argv.insert(UnsafeMutablePointer(mutating: executable), at: 0)
            _ = execv(executable, &argv)
            return errno
        }
        fail("Cannot execute \(path): \(String(cString: strerror(code))). Reinstall Santty.", status: code == ENOENT ? 127 : 126)
    }

    private static func fail(_ message: String, status: Int32) -> Never {
        FileHandle.standardError.write(Data("santty: \(message)\n".utf8))
        exit(status)
    }
}
