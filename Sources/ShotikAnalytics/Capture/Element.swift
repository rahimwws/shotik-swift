// Element identity for a tap (PROTOCOL.md 4.1): a short path of meaningful view names plus #accessibilityIdentifier,
// the id prop, a label by the labels option (Privacy.swift tapLabel: the element's own accessibility label or its
// identifier as words; visible also its text), dead = nothing interactive under the touch, input = a text input (never
// labelled), masked = inside a mask or a secure text field (no label, no position). UIKit derives a label or button's
// accessibility label from its text, so a label equal to the element's own text counts as visible text; SwiftUI's
// accessibility elements always carry their text as label, so they are labelled only under visible. Order: a .shotikTag (Tag.swift), then the
// accessibility elements of the hosting views (AXCache; SwiftUI only vends them while an assistive technology or UI-test
// automation is attached), then the UIKit hit-test chain. SwiftUI taps without either carry el "View", no label, no id.

#if canImport(UIKit) && !os(watchOS)
import QuartzCore
import ShotikCore
import UIKit

@MainActor
enum AXCache {
    struct Node {
        var frame: CGRect
        var traits: UIAccessibilityTraits
        var id: String?
        var label: String?
        var input: Bool
        var interactive: Bool
    }

    struct Root {
        var names: [String]
        var nodes: [Node]
    }

    private static var roots: [Root] = []
    private static var frames: [AXRootFrame] = []
    private static weak var window: UIWindow?
    private static var valid = false
    private static var hostingCache: [ObjectIdentifier: Bool] = [:]
    private static let idSelector = NSSelectorFromString("accessibilityIdentifier")

    static func invalidate() { valid = false }

    static func isHosting(_ v: UIView) -> Bool {
        let key = ObjectIdentifier(type(of: v))
        if let c = hostingCache[key] { return c }
        let r = NSStringFromClass(type(of: v)).contains("HostingView")
        hostingCache[key] = r
        return r
    }

    // Every visible hosting view in the window, front-most first, then their accessibility elements, until the budget
    // runs out (what was read by then is kept).
    static func build(_ w: UIWindow, budget: CFTimeInterval = 0.002) {
        let deadline = CACurrentMediaTime() + budget
        var hosts: [UIView] = []
        collect(w, &hosts)
        var outRoots: [Root] = []
        var outFrames: [AXRootFrame] = []
        let space = w.screen.coordinateSpace
        for h in hosts {
            if CACurrentMediaTime() > deadline { break }
            var nodes: [Node] = []
            var count = 0
            func visit(_ o: NSObject, _ depth: Int) {
                guard depth < 14, count < 800, CACurrentMediaTime() < deadline else { return }
                let kids: [NSObject]
                if let a = o.accessibilityElements as? [NSObject] {
                    kids = a
                } else {
                    let n = o.accessibilityElementCount()
                    kids = n > 0 && n != NSNotFound ? (0..<min(n, 300)).compactMap { o.accessibilityElement(at: $0) as? NSObject } : []
                }
                for k in kids {
                    count += 1
                    if count >= 800 { return }
                    if k.isAccessibilityElement {
                        let f = k.accessibilityFrame
                        if f.width > 0, f.height > 0 {
                            let traits = k.accessibilityTraits
                            let view = k as? UIView
                            let input = traits.contains(.searchField) || traits.rawValue & 0x40000 != 0 || view.map(Element.isInput) == true
                            let id = k.responds(to: idSelector) ? (k.perform(idSelector)?.takeUnretainedValue() as? String).flatMap { $0.isEmpty ? nil : $0 } : nil
                            nodes.append(Node(frame: f, traits: traits, id: id, label: input ? nil : k.accessibilityLabel, input: input,
                                              interactive: input || Element.interactive(traits)))
                        }
                    }
                    visit(k, depth + 1)
                }
            }
            visit(h, 0)
            var names: [String] = []
            var s = h.superview
            while let x = s, names.count < 2 {
                if let n = Element.name(x) { names.insert(n, at: 0) }
                s = x.superview
            }
            outRoots.append(Root(names: names, nodes: nodes))
            outFrames.append(AXRootFrame(frame: h.convert(h.bounds, to: space), nodes: nodes.map { AXCandidate(frame: $0.frame, interactive: $0.interactive) }))
        }
        roots = outRoots
        frames = outFrames
        window = w
        valid = true
    }

    private static func collect(_ v: UIView, _ out: inout [UIView]) {
        for s in v.subviews.reversed() where !s.isHidden && s.alpha > 0.01 {
            if isHosting(s) { out.append(s) } else { collect(s, &out) }
        }
    }

    // The front-most hosting view under the point and its element there. nil when no hosting view covers the point or
    // it exposes no accessibility elements at all (then the hit-test chain decides).
    static func lookup(_ w: UIWindow, screenPoint p: CGPoint) -> (root: Root, node: Node?)? {
        if !valid || window !== w { build(w) }
        guard let hit = AXPick.pick(frames, at: p), !roots[hit.root].nodes.isEmpty else { return nil }
        let r = roots[hit.root]
        return (r, hit.node.map { r.nodes[$0] })
    }
}

@MainActor
enum Element {
    struct Found: Sendable {
        var el: String
        var id: String?
        var label: String?
        var dead: Bool
        var input: Bool
        var masked = false
    }

    // The labels option, set from the config on install.
    static var labels: ShotikLabels = .a11y
    private static var nameCache: [ObjectIdentifier: String] = [:]
    private static var swiftUICache: [ObjectIdentifier: Bool] = [:]

    static let generic: Set<String> = [
        "View", "StackView", "ScrollView", "TableView", "CollectionView", "Window", "TransitionView", "DropShadowView", "LayoutContainerView",
        "NavigationTransitionView", "ViewControllerWrapperView", "TableViewCellContentView", "CollectionViewCellContentView", "VisualEffectView",
        "Label", "ImageView", "TableViewCell", "CollectionViewCell", "Control", "ContentView", "WrapperView",
    ]

    static func isSwiftUI(_ v: UIView) -> Bool {
        let key = ObjectIdentifier(type(of: v))
        if let c = swiftUICache[key] { return c }
        let s = NSStringFromClass(type(of: v))
        let r = s.contains("SwiftUI") || s.contains("Hosting") || s.contains("PlatformView")
        swiftUICache[key] = r
        return r
    }

    // Class name without module, generics or the UI prefix; nil for generic containers and private classes.
    static func name(_ v: UIView) -> String? {
        let key = ObjectIdentifier(type(of: v))
        if let c = nameCache[key] { return c.isEmpty ? nil : c }
        var n = String(describing: type(of: v))
        if let i = n.firstIndex(of: "<") { n = String(n[..<i]) }
        if let i = n.lastIndex(of: ".") { n = String(n[n.index(after: i)...]) }
        if n.hasPrefix("UI"), n.count > 2, n[n.index(n.startIndex, offsetBy: 2)].isUppercase { n = String(n.dropFirst(2)) }
        if n.hasPrefix("_") || generic.contains(n) || isSwiftUI(v) { n = "" }
        nameCache[key] = n
        return n.isEmpty ? nil : n
    }

    static func isInput(_ v: UIView) -> Bool {
        v is UITextField || (v as? UITextView)?.isEditable == true || v is UISearchBar
    }

    static func isInteractive(_ v: UIView) -> Bool {
        if isSwiftUI(v) { return false }
        if let c = v as? UIControl { return c.isEnabled }
        if v is UITableViewCell || v is UICollectionViewCell { return true }
        if v.accessibilityTraits.contains(.button) || v.accessibilityTraits.contains(.link) { return true }
        if v is UIScrollView { return false }
        return v.gestureRecognizers?.contains { g in
            g.isEnabled && !(g is TapRecognizer) && (g is UITapGestureRecognizer || g is UILongPressGestureRecognizer)
        } == true
    }

    // A subview's rect in window coordinates from its parent's, without a convert per view; transformed views convert.
    static func childRect(_ c: UIView, in parentRect: CGRect, of parent: UIView, window: UIWindow) -> CGRect {
        guard CATransform3DIsIdentity(c.layer.transform) else { return c.convert(c.bounds, to: window) }
        let f = c.frame
        return CGRect(x: parentRect.minX + f.minX - parent.bounds.minX, y: parentRect.minY + f.minY - parent.bounds.minY, width: f.width, height: f.height)
    }

    // A table or collection cell's index path, from the list view it sits in.
    static func cellIndex(_ cell: UIView) -> IndexPath? {
        var s = cell.superview
        for _ in 0..<3 {
            if let t = s as? UITableView, let c = cell as? UITableViewCell { return t.indexPath(for: c) }
            if let l = s as? UICollectionView, let c = cell as? UICollectionViewCell { return l.indexPath(for: c) }
            s = s?.superview
        }
        return nil
    }

    // The nearest scroll view around the touched view that scrolls along the touch's axis (a horizontal drag on a carousel
    // inside a vertical feed scrolls the carousel, a vertical one the feed). Text views don't count.
    static func scrollHost(_ hit: UIView?, hz: Bool) -> UIScrollView? {
        var v = hit
        for _ in 0..<80 {
            guard let x = v else { return nil }
            if let s = x as? UIScrollView, !(x is UITextView), s.isScrollEnabled {
                let inset = s.adjustedContentInset
                let scrolls = hz ? s.contentSize.width + inset.left + inset.right > s.bounds.width || s.alwaysBounceHorizontal
                    : s.contentSize.height + inset.top + inset.bottom > s.bounds.height || s.alwaysBounceVertical
                if scrolls { return s }
            }
            v = x.superview
        }
        return nil
    }

    // A container's offset along the axis (0 at the top or leading edge, insets included), its content length and its
    // visible length, in points.
    static func offset(_ s: UIScrollView, hz: Bool) -> (off: Double, len: Double, vis: Double) {
        let inset = s.adjustedContentInset
        return hz ? (Double(s.contentOffset.x + inset.left), Double(s.contentSize.width), Double(s.bounds.width))
            : (Double(s.contentOffset.y + inset.top), Double(s.contentSize.height), Double(s.bounds.height))
    }

    // A scroll container's identity by the tap's rules: up to two meaningful class names from it upward plus
    // #accessibilityIdentifier, and an id that is the identifier, else "h" + the hash of its index path from the window.
    static func container(_ v: UIView) -> (el: String, id: String) {
        let ident = v.accessibilityIdentifier.flatMap { $0.isEmpty ? nil : $0 }
        var names: [String] = []
        var path: [Int] = []
        var x: UIView? = v
        while let c = x, path.count < 80 {
            if names.count < 2, let n = name(c) { names.insert(n, at: 0) }
            if let s = c.superview { path.insert(s.subviews.firstIndex(of: c) ?? 0, at: 0) }
            x = c.superview
        }
        let el = (names.isEmpty ? "ScrollView" : names.joined(separator: ">")) + (ident.map { "#" + $0 } ?? "")
        return (el, ident ?? "h" + String(fnv1a(path.map(String.init).joined(separator: ".")), radix: 36))
    }

    static func scrollView(_ hit: UIView?) -> UIScrollView? {
        var v = hit
        while let x = v {
            if let s = x as? UIScrollView, !(x is UITextView), s.contentSize.height > s.bounds.height { return s }
            v = x.superview
        }
        return nil
    }

    // After the touch: the .shotikTag found at touch time, else the accessibility element under the point (when the
    // app exposes them), else the UIKit hit-test chain. Stops at the deadline and keeps what it found by then.
    static func identify(window: UIWindow, point: CGPoint, tag: TagHit?) -> Found {
        let deadline = CACurrentMediaTime() + 0.002
        let masked = MaskRegistry.contains(point, in: window)
        if let tag {
            return Found(el: "Tag#" + tag.id, id: tag.id, label: masked ? nil : tapLabel(labels, a11y: tag.label, id: tag.id, visible: nil), dead: false,
                         input: false, masked: masked)
        }
        if let (root, node) = AXCache.lookup(window, screenPoint: window.convert(point, to: window.screen.coordinateSpace)) {
            let base = root.names.suffix(2).joined(separator: ">")
            guard let node else { return Found(el: base.isEmpty ? "View" : base, dead: true, input: false, masked: masked) }
            let path = (root.names + [role(node.traits)]).suffix(2).joined(separator: ">")
            return Found(el: (node.input ? "TextInput" : path) + (node.id.map { "#" + $0 } ?? ""), id: node.id,
                         label: masked || node.input ? nil : tapLabel(labels, a11y: nil, id: node.id, visible: node.label), dead: !node.interactive,
                         input: node.input, masked: masked)
        }
        return resolve(window: window, point: point, masked: masked, deadline: deadline)
    }

    // The hit-test chain (ChainRule picks the handler). Id and label come from the element itself only, never from a
    // container or a title around it; without an element there is no label.
    static func resolve(window: UIWindow, point: CGPoint, masked m: Bool, deadline: CFTimeInterval) -> Found {
        let hit = window.hitTest(point, with: nil)
        var chain: [UIView] = []
        var info: [ChainView] = []
        var masked = m
        var v = hit
        while let x = v, chain.count < 80, CACurrentMediaTime() < deadline {
            if x.shotikMasked { masked = true }
            let sw = isSwiftUI(x) || AXCache.isHosting(x)
            chain.append(x)
            info.append(ChainView(swiftUI: sw, control: x is UIControl && !sw, input: isInput(x), interactive: !sw && isInteractive(x)))
            v = x.superview
        }
        let rule = ChainRule.handler(info)
        let handler = rule.index.map { chain[$0] }
        let target = handler ?? (rule.swiftUI ? nil : hit)
        let input = target.map(isInput) == true
        if (target as? UITextField)?.isSecureTextEntry == true { masked = true }
        let id = target?.accessibilityIdentifier.flatMap { $0.isEmpty ? nil : $0 }
        var label: String?
        if !masked && !input, let t = target {
            let visible = handler != nil ? textUnder(t) : (t as? UILabel)?.text
            let own = t.accessibilityLabel.flatMap { a in
                a.isEmpty || a == visible || a == (t as? UILabel)?.text || a == (t as? UIButton)?.currentTitle ? nil : a
            }
            label = tapLabel(labels, a11y: own, id: id, visible: visible)
        }
        var names: [String] = []
        if let i = rule.index {
            for x in chain[i...] where names.count < 2 {
                if let n = name(x) { names.insert(n, at: 0) }
            }
        }
        let elName = names.joined(separator: ">")
        let el = (input ? "TextInput" : elName.isEmpty ? (handler != nil ? "Control" : "View") : elName) + (id.map { "#" + $0 } ?? "")
        return Found(el: el, id: id, label: label, dead: handler == nil && !input && !rule.swiftUI, input: input, masked: masked)
    }

    static func interactive(_ t: UIAccessibilityTraits) -> Bool {
        if t.contains(.button) || t.contains(.link) || t.contains(.adjustable) || t.contains(.keyboardKey) || t.contains(.searchField) { return true }
        if #available(iOS 17.0, *), t.contains(.toggleButton) { return true }
        return t.rawValue & 0x40000 != 0
    }

    static func role(_ t: UIAccessibilityTraits) -> String {
        if #available(iOS 17.0, *), t.contains(.toggleButton) { return "Toggle" }
        if t.contains(.button) { return "Button" }
        if t.contains(.link) { return "Link" }
        if t.contains(.adjustable) { return "Adjustable" }
        if t.contains(.image) { return "Image" }
        if t.contains(.header) { return "Header" }
        if t.contains(.staticText) { return "Text" }
        return "View"
    }

    static func textUnder(_ v: UIView?) -> String? {
        guard let v else { return nil }
        var out: [String] = []
        var n = 0
        func walk(_ x: UIView) {
            guard n < 60, out.joined(separator: " ").count < 40 else { return }
            n += 1
            if let l = x as? UILabel, let t = l.text, !t.isEmpty { out.append(t) } else if let b = x as? UIButton, let t = b.currentTitle, !t.isEmpty { out.append(t) }
            for s in x.subviews where !s.isHidden { walk(s) }
        }
        walk(v)
        let s = out.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }
}
#endif
