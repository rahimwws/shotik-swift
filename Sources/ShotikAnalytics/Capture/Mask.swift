// Privacy masking. view.shotikMasked = true (UIKit) or .shotikMask() (SwiftUI, which overlays a non-interactive marker
// view) hides everything inside from tap labels and draws it as one "m" box in wireframes. Text inputs, secure ones
// included, are always treated as inputs: no label, no value, an "n" box. Plus the SwiftUI screen modifier.

#if canImport(UIKit) && !os(watchOS)
import SwiftUI
import UIKit

nonisolated(unsafe) private var maskKey: UInt8 = 0

@MainActor
enum MaskRegistry {
    static let views = NSHashTable<UIView>.weakObjects()

    static func rects(in window: UIWindow) -> [CGRect] {
        views.allObjects.compactMap { v in
            guard v.window === window, !v.isHidden else { return nil }
            return v.convert(v.bounds, to: window)
        }
    }

    static func contains(_ p: CGPoint, in window: UIWindow) -> Bool {
        views.count > 0 && rects(in: window).contains { $0.contains(p) }
    }
}

extension UIView {
    // Masks this view and everything inside it in Shotik analytics.
    @objc public var shotikMasked: Bool {
        get { objc_getAssociatedObject(self, &maskKey) != nil }
        set {
            objc_setAssociatedObject(self, &maskKey, newValue ? true : nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            if newValue { MaskRegistry.views.add(self) } else { MaskRegistry.views.remove(self) }
        }
    }
}

struct ShotikMaskMarker: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.isAccessibilityElement = false
        v.shotikMasked = true
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

struct ShotikScreenModifier: ViewModifier {
    let name: String

    func body(content: Content) -> some View {
        content.onAppear { ShotikAnalytics.screen(name) }
    }
}

extension View {
    // Hides this view from tap labels and wireframes.
    public func shotikMask() -> some View {
        overlay(ShotikMaskMarker().allowsHitTesting(false).accessibilityHidden(true))
    }

    // Names the screen this view shows; wins over automatic names.
    public func shotikScreen(_ name: String) -> some View {
        modifier(ShotikScreenModifier(name: name))
    }
}
#endif
