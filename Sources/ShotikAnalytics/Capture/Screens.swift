// Screen names from the view controller tree: the top controller after presentation, navigation, tab and container
// hops, named by its navigation title or title, else its class (Swift module prefix and generics stripped). Hosting
// controllers without a title are skipped (name SwiftUI screens with .shotikScreen), and so are system classes.

#if canImport(UIKit) && !os(watchOS)
import UIKit

@MainActor
enum Screens {
    static func top(_ root: UIViewController) -> UIViewController {
        var v = root
        for _ in 0..<32 {
            if let p = v.presentedViewController, !p.isBeingDismissed {
                v = p
                continue
            }
            if let n = v as? UINavigationController, let t = n.topViewController {
                v = t
                continue
            }
            if let t = v as? UITabBarController, let s = t.selectedViewController {
                v = s
                continue
            }
            if let p = v as? UIPageViewController, let f = p.viewControllers?.first {
                v = f
                continue
            }
            let kids = v.children.filter { $0.isViewLoaded && $0.view.window != nil && !$0.view.isHidden }
            if let n = kids.first(where: { $0 is UINavigationController || $0 is UITabBarController }) {
                v = n
                continue
            }
            if kids.count == 1, kids[0].view.bounds.width >= v.view.bounds.width * 0.9 {
                v = kids[0]
                continue
            }
            break
        }
        return v
    }

    static func name(_ vc: UIViewController, allowHosting: Bool) -> String? {
        let cls = NSStringFromClass(type(of: vc))
        let swiftUI = cls.contains("SwiftUI") || cls.contains("Hosting")
        if swiftUI && !allowHosting { return nil }
        if let t = vc.navigationItem.title ?? vc.title, !t.isEmpty { return String(t.prefix(80)) }
        guard !swiftUI, cls.contains(".") else { return nil }
        var n = String(describing: type(of: vc))
        if let i = n.firstIndex(of: "<") { n = String(n[..<i]) }
        if let i = n.lastIndex(of: ".") { n = String(n[n.index(after: i)...]) }
        return n.isEmpty || n.hasPrefix("_") ? nil : n
    }
}
#endif
