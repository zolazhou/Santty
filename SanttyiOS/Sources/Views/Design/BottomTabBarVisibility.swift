import SwiftUI
import UIKit

/// Controls tab bar visibility in concrete panes, hiding horizontal tab bars (both bottom iPhone
/// bars and top iPad bars) while keeping vertical side rails visible (such as iPhone Duo's
/// leading safe-area rail).
@MainActor
final class BottomTabBarVisibility {
    private var requestedHidden = false
    private weak var hiddenTabBarController: UITabBarController?

    /// Returns `true` when the tab bar is laid out horizontally (bottom or top, or not yet laid
    /// out). Vertical side rails (`height >= width`, e.g. iPhone Duo's leading rail) return `false`.
    static func isHorizontalTabBar(barBounds: CGRect) -> Bool {
        barBounds.isEmpty || barBounds.width > barBounds.height
    }

    static func isHorizontalTabBar(in tabBarController: UITabBarController) -> Bool {
        isHorizontalTabBar(barBounds: tabBarController.tabBar.bounds)
    }

    func setHidden(_ hidden: Bool, in tabBarController: UITabBarController?, animated: Bool = false) {
        requestedHidden = hidden
        update(in: tabBarController, animated: animated)
    }

    func update(in tabBarController: UITabBarController?, animated: Bool = false) {
        guard let tabBarController else { return }
        // Hidden bars retain their layout dimensions, including Duo's vertical rail.
        let shouldHide = requestedHidden && Self.isHorizontalTabBar(in: tabBarController)
        let isHidden: Bool
        if #available(iOS 18.0, *) {
            isHidden = tabBarController.isTabBarHidden
        } else {
            isHidden = tabBarController.tabBar.isHidden
        }

        if shouldHide {
            hiddenTabBarController = tabBarController
            guard !isHidden else { return }
        } else {
            guard hiddenTabBarController === tabBarController else { return }
            hiddenTabBarController = nil
            guard isHidden else { return }
        }

        if #available(iOS 18.0, *) {
            tabBarController.setTabBarHidden(shouldHide, animated: animated)
        } else {
            tabBarController.tabBar.isHidden = shouldHide
        }
    }

    func restoreIfOwned(animated: Bool = false) {
        guard let tabBarController = hiddenTabBarController else { return }
        hiddenTabBarController = nil
        if #available(iOS 18.0, *) {
            if tabBarController.isTabBarHidden {
                tabBarController.setTabBarHidden(false, animated: animated)
            }
        } else {
            tabBarController.tabBar.isHidden = false
        }
    }
}

extension View {
    /// Hides the enclosing `UITabBarController`'s tab bar when `isHidden` is `true` and the tab
    /// bar is laid out horizontally (bottom or top). Vertical side rails (e.g. iPhone Duo's
    /// leading/trailing rail) remain visible.
    func hidesBottomTabBar(_ isHidden: Bool) -> some View {
        overlay(alignment: .topLeading) {
            BottomTabBarVisibilityBridge(isHidden: isHidden)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct BottomTabBarVisibilityBridge: UIViewRepresentable {
    let isHidden: Bool

    func makeUIView(context: Context) -> BottomTabBarVisibilityProbeView {
        let view = BottomTabBarVisibilityProbeView()
        view.applyRequestedHidden(isHidden, animated: false)
        return view
    }

    func updateUIView(_ uiView: BottomTabBarVisibilityProbeView, context: Context) {
        uiView.applyRequestedHidden(isHidden, animated: uiView.window != nil)
    }

    static func dismantleUIView(_ uiView: BottomTabBarVisibilityProbeView, coordinator: ()) {
        uiView.restoreIfOwned(animated: false)
    }
}

private final class BottomTabBarVisibilityProbeView: UIView {
    private let visibility = BottomTabBarVisibility()
    private var requestedHidden = false
    private var traitRegistration: (any UITraitChangeRegistration)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear

        traitRegistration = registerForTraitChanges(
            [UITraitHorizontalSizeClass.self, UITraitVerticalSizeClass.self]
        ) { (self: BottomTabBarVisibilityProbeView, _) in
            if self.window != nil {
                self.visibility.update(in: self.resolvedTabBarController(), animated: false)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyRequestedHidden(_ hidden: Bool, animated: Bool) {
        let changed = requestedHidden != hidden
        requestedHidden = hidden
        guard window != nil else { return }
        visibility.setHidden(hidden, in: resolvedTabBarController(), animated: animated && changed)
    }

    func restoreIfOwned(animated: Bool) {
        visibility.restoreIfOwned(animated: animated)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            if !requestedHidden {
                visibility.restoreIfOwned(animated: false)
            }
        } else {
            visibility.setHidden(requestedHidden, in: resolvedTabBarController(), animated: false)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if window != nil {
            visibility.update(in: resolvedTabBarController(), animated: false)
        }
    }

    private func resolvedTabBarController() -> UITabBarController? {
        var responder: UIResponder? = next
        while let current = responder {
            if let tab = current as? UITabBarController {
                return tab
            }
            if let vc = current as? UIViewController, let tab = vc.tabBarController {
                return tab
            }
            responder = current.next
        }
        if let root = window?.rootViewController {
            return findEnclosingTabBarController(from: root)
        }
        return nil
    }

    private func findEnclosingTabBarController(from root: UIViewController) -> UITabBarController? {
        if let tab = root as? UITabBarController, isDescendant(of: tab.view) {
            return tab
        }
        for child in root.children {
            if let found = findEnclosingTabBarController(from: child) {
                return found
            }
        }
        return nil
    }
}
