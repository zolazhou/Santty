import AppKit

@MainActor
enum SanttyTypography {
    static let paneTitle = NSFont.systemFont(ofSize: 15, weight: .semibold)
    static let rowTitle = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let body = NSFont.systemFont(ofSize: 13)
    static let detail = NSFont.systemFont(ofSize: 11)
    static let badge = NSFont.systemFont(ofSize: 11, weight: .medium)
}
