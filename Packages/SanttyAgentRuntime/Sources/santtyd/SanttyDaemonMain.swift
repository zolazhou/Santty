import Foundation
import SanttyAgentRuntime

@main
struct SanttyDaemonMain {
    static func main() async {
        let code = await SanttyDaemonCLI.run()
        exit(code)
    }
}
