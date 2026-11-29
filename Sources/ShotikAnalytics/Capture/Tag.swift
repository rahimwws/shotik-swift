// .shotikTag("continue"): a stable id (and optional label) for a SwiftUI tap target. SwiftUI keeps its accessibility
// tree empty unless an assistive technology or UI-test automation is attached, so plain SwiftUI taps carry no
// element id; a tag fixes that without swizzling. It adds a passive background marker view (no hit testing, hidden
// from accessibility) and a registry of markers. At touch time the tap looks up the tags under the finger in the
// window's front-most layer (a presented sheet covers the screen below it), smallest first; their frames are read
// from the marker's own layer geometry at that moment, so scrolling, sheets and layout changes need no bookkeeping.
// In a List or Form the tagged view can be as narrow as its text while the whole row is the tap target, so a tag that
// is alone in its row also owns the rest of the row (TagPick).

#if canImport(UIKit) && !os(watchOS)
import SwiftUI
import UIKit

@MainActor
enum TagRegistry {
    static let markers = NSHashTable<TagMarkerView>.weakObjects()
    static var order = 0

    // The tag under the point, or nil. Pointer walks and a few rect conversions; at most 64 markers are looked at.
    static func hit(_ window: UIWindow, _ p: CGPoint) -> TagHit? {
        guard markers.count > 0 else { return nil }
        var candidates: [TagCandidate] = []
        var views: [TagMarkerView] = []
        var seen = 0
        for m in markers.allObjects where m.window === window {
            seen += 1
            if seen > 64 { break }
            let f = m.convert(m.bounds, to: window)
            var rowFrame = m.row.map { $0.convert($0.bounds, to: window) }
            if let r = m.row, !f.contains(p), rowFrame?.contains(p) == true, !m.isDescendant(of: r) {
                m.row = row(of: m)
                rowFrame = m.row.map { $0.convert($0.bounds, to: window) }
            }
            guard f.contains(p) || rowFrame?.contains(p) == true, let layer = visibleLayer(of: m, in: window) else { continue }
            candidates.append(TagCandidate(frame: f, layer: layer, order: m.order, row: m.row.map { ObjectIdentifier($0).hashValue }, rowFrame: rowFrame))
            views.append(m)
        }
        guard !candidates.isEmpty, let i = TagPick.pick(candidates, at: p, frontLayer: frontLayer(window, p)) else { return nil }
        return TagHit(id: views[i].tagID, label: views[i].tagLabel)
    }

    // The table or collection cell around a view (a List/Form row), found once when the marker joins a window.
    static func row(of v: UIView) -> UIView? {
        var s = v.superview
        while let x = s {
            if x is UITableViewCell || x is UICollectionViewCell { return x }
            if x is UIWindow { return nil }
            s = x.superview
        }
        return nil
    }

    // The window's top-level subview in front at the point (a presented sheet's container over the root's).
    static func frontLayer(_ w: UIWindow, _ p: CGPoint) -> Int {
        let subs = w.subviews
        for i in subs.indices.reversed() where !subs[i].isHidden && subs[i].alpha > 0.01 && subs[i].isUserInteractionEnabled && subs[i].frame.contains(p) {
            return i
        }
        return -1
    }

    // The index of the top-level subview the marker sits in; nil when the marker or an ancestor is hidden.
    static func visibleLayer(of v: UIView, in w: UIWindow) -> Int? {
        var x: UIView = v
        while let s = x.superview {
            if x.isHidden || x.alpha <= 0.01 { return nil }
            if s === w { return w.subviews.firstIndex { $0 === x } }
            x = s
        }
        return nil
    }
}

final class TagMarkerView: UIView {
    var tagID = ""
    var tagLabel: String?
    var order = 0
    weak var row: UIView?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            TagRegistry.order += 1
            order = TagRegistry.order
            row = TagRegistry.row(of: self)
            TagRegistry.markers.add(self)
        } else {
            row = nil
            TagRegistry.markers.remove(self)
        }
    }
}

struct ShotikTagMarker: UIViewRepresentable {
    let id: String
    let label: String?

    func makeUIView(context: Context) -> TagMarkerView {
        let v = TagMarkerView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.isAccessibilityElement = false
        v.tagID = id
        v.tagLabel = label
        return v
    }

    func updateUIView(_ v: TagMarkerView, context: Context) {
        v.tagID = id
        v.tagLabel = label
    }
}

extension View {
    // A stable element id for taps on this view (sent as the id prop and as #id on el), plus an optional label. Put it
    // on tap targets: CTAs, paywall plans, onboarding steps, Help. Labels are developer text, so never put personal data
    // in them.
    public func shotikTag(_ id: String, label: String? = nil) -> some View {
        background(ShotikTagMarker(id: id, label: label).allowsHitTesting(false).accessibilityHidden(true))
    }
}
#endif
