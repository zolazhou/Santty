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
    /// leading safe-area rail) remain visible.
    func hidesBottomTabBar(_ isHidden: Bool) -> some View {
        background(BottomTabBarVisibilityBridge(isHidden: isHidden))
    }
}

private struct BottomTabBarVisibilityBridge: UIViewControllerRepresentable {
    let isHidden: Bool

    func makeUIViewController(context: Context) -> BottomTabBarVisibilityController {
        let controller = BottomTabBarVisibilityController()
        controller.applyRequestedHidden(isHidden, animated: false)
        return controller
    }

    func updateUIViewController(_ uiViewController: BottomTabBarVisibilityController, context: Context) {
        uiViewController.applyRequestedHidden(isHidden, animated: uiViewController.view.window != nil)
    }

    static func dismantleUIViewController(_ uiViewController: BottomTabBarVisibilityController, coordinator: ()) {
        uiViewController.restoreIfOwned(animated: false)
    }
}

private final class BottomTabBarVisibilityController: UIViewController {
    private let visibility = BottomTabBarVisibility()
    private var requestedHidden = false
    private var traitRegistration: (any UITraitChangeRegistration)?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear

        traitRegistration = registerForTraitChanges(
            [UITraitHorizontalSizeClass.self, UITraitVerticalSizeClass.self]
        ) { (self: BottomTabBarVisibilityController, _) in
            if self.view.window != nil {
                self.visibility.update(in: self.resolvedTabBarController(), animated: false)
            }
        }
    }

    func applyRequestedHidden(_ hidden: Bool, animated: Bool) {
        let changed = requestedHidden != hidden
        requestedHidden = hidden
        guard viewIfLoaded?.window != nil else { return }
        visibility.setHidden(hidden, in: resolvedTabBarController(), animated: animated && changed)
    }

    func restoreIfOwned(animated: Bool) {
        visibility.restoreIfOwned(animated: animated)
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil {
            visibility.restoreIfOwned(animated: false)
        } else if viewIfLoaded?.window != nil {
            visibility.setHidden(requestedHidden, in: resolvedTabBarController(), animated: false)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        visibility.setHidden(requestedHidden, in: resolvedTabBarController(), animated: animated)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        visibility.setHidden(requestedHidden, in: resolvedTabBarController(), animated: false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if view.window != nil {
            visibility.update(in: resolvedTabBarController(), animated: false)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if !requestedHidden {
            visibility.restoreIfOwned(animated: animated)
        }
    }

    private func resolvedTabBarController() -> UITabBarController? {
        if let tabBarController {
            return tabBarController
        }
        var currentParent = parent
        while let vc = currentParent {
            if let tab = vc as? UITabBarController {
                return tab
            }
            if let tab = vc.tabBarController {
                return tab
            }
            currentParent = vc.parent
        }
        var responder: UIResponder? = view.superview
        while let current = responder {
            if let tab = current as? UITabBarController {
                return tab
            }
            if let vc = current as? UIViewController, let tab = vc.tabBarController {
                return tab
            }
            responder = current.next
        }
        return nil
    }
}
