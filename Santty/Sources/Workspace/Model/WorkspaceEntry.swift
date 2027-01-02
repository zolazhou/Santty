import Foundation

enum WorkspaceKind: String, Codable, Sendable {
    case local, herdr
    var title: String { self == .local ? "Local Workspace" : "Persistent Workspace" }
    var symbol: String { self == .local ? "desktopcomputer" : "terminal" }
}

struct WorkspaceEntry: Equatable, Identifiable {
    let reference: UUID
    let name: String
    var kind: WorkspaceKind = .local
    var remote: HerdrRemote? = nil
    var detail: String { remote?.name ?? kind.title }
    var symbol: String { remote == nil ? kind.symbol : "network" }
    var id: String { kind.rawValue + "." + reference.uuidString }
}
