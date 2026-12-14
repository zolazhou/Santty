import AppKit

enum SanttyMetrics {
    static let nativeContentInset: CGFloat = 2
    static let listPadding: CGFloat = 14
    static let rowSpacing: CGFloat = 6
    static let rowCornerRadius: CGFloat = 8
    static let badgeInset: CGFloat = 8
    static let badgeCornerRadius: CGFloat = 5

    static func listTitleFrame(in bounds: NSRect) -> NSRect {
        NSRect(x: listPadding, y: 12, width: max(0, bounds.width - listPadding * 2), height: 22)
    }

    static func listContentFrame(in bounds: NSRect) -> NSRect {
        let title = listTitleFrame(in: bounds)
        let y = title.maxY + 10
        return NSRect(x: listPadding, y: y, width: title.width, height: max(0, bounds.height - y - listPadding))
    }
}
