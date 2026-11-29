// Replay walk (PROTOCOL.md 4.7) on the main thread: the key window's view tree, SwiftUI included through the UIKit views
// its hosting views are made of, nodes intersecting the window grown by half a window on each side, preorder, at most 600
// nodes. Keys are base36 FNV-1a of kind + the index path from the window ("0.2.1.4"; a table or collection cell uses
// "r" + its row, so a row keeps its key when rows above it go). Inside a scroll view, nodes are in its content space
// (in = its key) and the scroll view's offset is one ScrollPos, so scrolling moves one offset instead of every node.
// Privacy: no text, value or pixel is ever read. Text is a bar in its color, images and web views boxes; text inputs,
// secure fields, shotikMasked views and everything under a .shotikMask() are one box with nothing inside walked.
// Encoding and the diff run on the SDK queue.

#if canImport(UIKit) && !os(watchOS)
import QuartzCore
import UIKit

@MainActor
enum ReplayWalker {
    private static let web: AnyClass? = NSClassFromString("WKWebView")

    static func walk(_ window: UIWindow, cap: Int = 600, maxVisits: Int = 4000) -> (nodes: [KeyedNode], scroll: [ReplayScroll]) {
        let bounds = window.bounds
        let grown = bounds.insetBy(dx: -bounds.width / 2, dy: -bounds.height / 2)
        let masks = MaskRegistry.rects(in: window)
        var nodes: [KeyedNode] = []
        var scroll: [ReplayScroll] = []
        var drawn = Set<Int>()
        var visits = 0
        nodes.reserveCapacity(cap)
        // r: the view's window rect; origin: what to subtract for the coordinate space its node is in (the window, or the
        // content of the scroll view inKey names).
        func visit(_ v: UIView, _ r: CGRect, _ path: String, _ origin: CGPoint, _ inKey: String?) {
            visits += 1
            guard nodes.count < cap, visits <= maxVisits, !v.isHidden, v.alpha > 0.01, r.width >= 2, r.height >= 2, r.intersects(grown) else { return }
            func push(_ kind: String, _ fill: String? = nil, _ radius: CGFloat = 0, rect: CGRect? = nil) -> String {
                let b = rect ?? r
                let key = String(fnv1a(kind + path), radix: 36)
                nodes.append(KeyedNode(key: key, kind: kind, x: Int((b.minX - origin.x).rounded()), y: Int((b.minY - origin.y).rounded()), w: Int(b.width.rounded()),
                                       h: Int(b.height.rounded()), fill: fill, radius: radius > 0 ? Double(radius) : nil, inKey: inKey))
                return key
            }
            let radius = v.layer.cornerRadius
            // A masked view (shotikMasked, or the marker .shotikMask() overlays) is one m box the size of the mask, drawn
            // by the first view found inside it, whichever of the two the walk reaches first.
            if let i = masks.firstIndex(where: { $0.contains(r) }) {
                if drawn.insert(i).inserted { _ = push("m", rect: masks[i]) }
                return
            }
            if v.shotikMasked || (v as? UITextField)?.isSecureTextEntry == true {
                _ = push("m")
                return
            }
            if let w = web, v.isKind(of: w) {
                _ = push("w")
                return
            }
            if Element.isInput(v) {
                _ = push("n", fill(v), radius)
                return
            }
            if let l = v as? UILabel {
                _ = push("t", WireframeWalker.hex(l.textColor, v))
                return
            }
            if let t = v as? UITextView {
                _ = push("t", WireframeWalker.hex(t.textColor, v))
                return
            }
            if v is UIImageView {
                _ = push("i", nil, radius)
                return
            }
            let sv = v as? UIScrollView
            let f = fill(v)
            let kind = Element.isInteractive(v) ? "b" : sv != nil ? "s" : "v"
            let key = kind != "v" || f != nil || v.layer.borderWidth > 0 ? push(kind, f, radius) : nil
            var space = origin
            var inner = inKey
            if let sv, let key {
                space = CGPoint(x: r.minX - sv.bounds.minX, y: r.minY - sv.bounds.minY)
                inner = key
                let x = Int(sv.contentOffset.x.rounded())
                scroll.append(ReplayScroll(node: key, y: Int(sv.contentOffset.y.rounded()), x: x == 0 ? nil : x))
            }
            for (i, c) in v.subviews.enumerated() {
                let row = c is UITableViewCell || c is UICollectionViewCell ? Element.cellIndex(c) : nil
                let seg = row.map { "r" + ($0.section > 0 ? String($0.section) + "_" : "") + String($0.item) } ?? String(i)
                visit(c, Element.childRect(c, in: r, of: v, window: window), path + "." + seg, space, inner)
            }
        }
        visit(window, bounds, "0", .zero, nil)
        return (nodes, scroll)
    }

    // An opaque background, from the view or its layer (SwiftUI colors are layer backgrounds).
    static func fill(_ v: UIView) -> String? {
        WireframeWalker.hex(v.backgroundColor ?? v.layer.backgroundColor.map { UIColor(cgColor: $0) }, v)
    }
}
#endif
