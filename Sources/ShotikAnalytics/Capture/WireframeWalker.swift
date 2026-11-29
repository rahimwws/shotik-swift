// Wireframe walk: a privacy-safe picture of the key window (PROTOCOL.md 4.4). Runs on main inside a 2 ms budget and
// 400 nodes; text is a bar, images a box, inputs never carry their value, masked subtrees are one "m" box. SwiftUI
// content contributes its accessibility elements' frames. Encoding happens later on the SDK queue.

#if canImport(UIKit) && !os(watchOS)
import UIKit

@MainActor
enum WireframeWalker {
    static func walk(_ window: UIWindow, budgetMs: Double = 2, cap: Int = 400) -> [WireNode] {
        var out: [WireNode] = []
        let start = CACurrentMediaTime()
        let bounds = window.bounds
        let masks = MaskRegistry.rects(in: window)
        var visited = 0
        func overBudget() -> Bool {
            visited += 1
            return out.count >= cap || (visited % 16 == 0 && (CACurrentMediaTime() - start) * 1000 > budgetMs)
        }
        func box(_ kind: String, _ r: CGRect, fill: String? = nil, radius: CGFloat = 0) {
            out.append(WireNode(kind, Int(r.minX.rounded()), Int(r.minY.rounded()), Int(r.width.rounded()), Int(r.height.rounded()), fill: fill,
                                radius: radius > 0 ? Double(radius) : nil))
        }
        func visit(_ v: UIView) {
            guard !overBudget(), !v.isHidden, v.alpha > 0.01 else { return }
            let r = v.convert(v.bounds, to: window)
            guard r.width >= 2, r.height >= 2, r.intersects(bounds) else { return }
            let radius = v.layer.cornerRadius
            if v.shotikMasked { return box("m", r) }
            if Element.isInput(v) { return box("n", r, fill: hex(v.backgroundColor, v), radius: radius) }
            if let l = v as? UILabel { return box("t", r, fill: hex(l.textColor, v)) }
            if let t = v as? UITextView { return box("t", r, fill: hex(t.textColor, v)) }
            if v is UIImageView { return box("i", r, radius: radius) }
            let fill = hex(v.backgroundColor, v)
            let kind = Element.isInteractive(v) ? "b" : (v is UIScrollView ? "s" : "v")
            if kind != "v" || fill != nil || v.layer.borderWidth > 0 { box(kind, r, fill: fill, radius: radius) }
            if Element.isSwiftUI(v), NSStringFromClass(type(of: v)).contains("HostingView") { accessibility(v) }
            for s in v.subviews { visit(s) }
        }
        func accessibility(_ host: UIView) {
            var budget = 300
            func node(_ n: NSObject, _ depth: Int) {
                guard depth < 10 else { return }
                let kids = (n.accessibilityElements as? [NSObject]) ?? []
                for k in kids {
                    budget -= 1
                    guard budget > 0, !overBudget() else { return }
                    if k is UIView { continue }
                    let f = window.convert(k.accessibilityFrame, from: window.screen.coordinateSpace)
                    if f.width < 2 || f.height < 2 || !f.intersects(bounds) || masks.contains(where: { $0.intersects(f) }) { continue }
                    if k.isAccessibilityElement {
                        let t = k.accessibilityTraits
                        let kind = Element.interactive(t) ? (t.contains(.searchField) || t.rawValue & 0x40000 != 0 ? "n" : "b") : t.contains(.image) ? "i" : "t"
                        box(kind, f)
                    }
                    node(k, depth + 1)
                }
            }
            node(host, 0)
        }
        visit(window)
        return out
    }

    static func hex(_ c: UIColor?, _ v: UIView) -> String? {
        guard let c = c?.resolvedColor(with: v.traitCollection) else { return nil }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard c.getRed(&r, green: &g, blue: &b, alpha: &a), a >= 0.999 else { return nil }
        func h(_ x: CGFloat) -> String {
            let s = String(Int((min(max(x, 0), 1) * 255).rounded()), radix: 16, uppercase: true)
            return s.count == 1 ? "0" + s : s
        }
        return "#" + h(r) + h(g) + h(b)
    }
}
#endif
