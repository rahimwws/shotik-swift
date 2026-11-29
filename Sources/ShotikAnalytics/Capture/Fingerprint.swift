// UI-state fingerprint walk (PROTOCOL.md 4.1 state) on the main thread: the interactive UIKit views visible in the key
// window, keyed by their accessibilityIdentifier or "h" + the hash of their index path below the nearest view
// controller's view, plus "c" + the index path of each visible table or collection cell. Hidden, transparent and
// accessibility-hidden subtrees are skipped, and so are clipped subtrees outside the window. SwiftUI counts where UIKit
// views back it (controls, list cells); its accessibility elements exist only while an assistive technology is attached.
// nil past the 1 ms budget, so a cut walk never reads as a change.

#if canImport(UIKit) && !os(watchOS)
import QuartzCore
import UIKit

@MainActor
enum Fingerprint {
    static func walk(_ window: UIWindow, budgetMs: Double = 1) -> (h: String, n: Int)? {
        let deadline = CACurrentMediaTime() + budgetMs / 1000
        let bounds = window.bounds
        var keys: [String] = []
        var path: [Int] = []
        var seen = 0
        var over = false
        func visit(_ v: UIView, _ r: CGRect, _ screen: Int) {
            guard !over else { return }
            seen += 1
            if seen % 32 == 0, CACurrentMediaTime() > deadline {
                over = true
                return
            }
            guard !v.isHidden, v.alpha > 0.01, !v.accessibilityElementsHidden else { return }
            let shown = r.width > 0 && r.height > 0 && r.intersects(bounds)
            let screen = v.next is UIViewController ? path.count : screen
            if v is UITableViewCell || v is UICollectionViewCell {
                guard shown else { return }
                if let ip = Element.cellIndex(v) { keys.append("c" + String(ip.section) + "." + String(ip.item)) }
            } else if shown, Element.isInteractive(v) || Element.isInput(v) {
                keys.append(v.accessibilityIdentifier.flatMap { $0.isEmpty ? nil : $0 }
                    ?? "h" + String(fnv1a(path[screen...].map(String.init).joined(separator: ".")), radix: 36))
            }
            if !shown && v.clipsToBounds { return }
            for (i, s) in v.subviews.enumerated() {
                path.append(i)
                visit(s, Element.childRect(s, in: r, of: v, window: window), screen)
                path.removeLast()
            }
        }
        visit(window, bounds, 0)
        return over ? nil : fingerprint(keys)
    }
}
#endif
