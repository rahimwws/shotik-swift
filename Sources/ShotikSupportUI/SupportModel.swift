// The widget's view model: SupportState on the main queue (coalesced by ShotikSupport.observe), plus what only the UI
// holds: the screenshot taken when the widget opens, and the time it opened (bubbles newer than that animate in).

#if canImport(UIKit) && !os(watchOS)
import ShotikCore
import ShotikSupport
import SwiftUI
import UIKit

@MainActor
final class SupportModel: ObservableObject {
    static let shared = SupportModel()

    @Published private(set) var state = SupportState()
    @Published var screenshot: UIImage?
    // Launchers on screen: the friction chip sits above one when there is.
    @Published var launchers = 0
    private(set) var openedAt = 0
    private var observation: ShotikObservation?

    func start() {
        guard observation == nil else { return }
        observation = ShotikSupport.observe { [weak self] s in self?.apply(s) }
    }

    private func apply(_ s: SupportState) {
        if s.open && !state.open {
            screenshot = Self.snapshotKeyWindow()
            openedAt = Int(Date().timeIntervalSince1970 * 1000)
            NotificationCenter.default.post(name: Shotik.overlayNotification, object: nil, userInfo: ["name": "Support", "open": true])
        }
        if !s.open && state.open {
            screenshot = nil
            NotificationCenter.default.post(name: Shotik.overlayNotification, object: nil, userInfo: ["name": "Support", "open": false])
        }
        if s != state { state = s }
    }

    // The app's key window as it looks when the widget opens, for the "Screenshot" attachment.
    static func snapshotKeyWindow() -> UIImage? {
        var window: UIWindow?
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes where scene.activationState == .foregroundActive {
            window = scene.windows.first { $0.isKeyWindow } ?? scene.windows.first
        }
        guard let w = window, w.bounds.width > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(2, w.screen.scale)
        format.opaque = true
        return UIGraphicsImageRenderer(bounds: w.bounds, format: format).image { _ in
            w.drawHierarchy(in: w.bounds, afterScreenUpdates: false)
        }
    }
}

// Images for messages: local files while sending, serverUrl + path after. Decoded off main at display size, kept in an
// in-memory cache only.
@MainActor
final class ImageStore {
    static let shared = ImageStore()
    private let cache = NSCache<NSString, UIImage>()
    private var loading: [String: Task<UIImage?, Never>] = [:]

    init() { cache.countLimit = 120 }

    func cached(_ key: String) -> UIImage? { cache.object(forKey: key as NSString) }

    func load(_ key: String, maxPixel: Int = 640) async -> UIImage? {
        if let i = cached(key) { return i }
        if let t = loading[key] { return await t.value }
        let t = Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let url = key.hasPrefix("file:") ? URL(string: key) : ShotikSupport.url(key) else { return nil }
            let data: Data?
            if url.isFileURL { data = try? Data(contentsOf: url) } else { data = try? await URLSession.shared.data(from: url).0 }
            guard let d = data, let src = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: maxPixel]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary).map { UIImage(cgImage: $0) }
        }
        loading[key] = t
        let img = await t.value
        loading[key] = nil
        if let img { cache.setObject(img, forKey: key as NSString) }
        return img
    }
}

struct MessageImageView: View {
    let key: String
    let width: CGFloat
    let height: CGFloat
    let radius: CGFloat
    let placeholder: Color
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            placeholder
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .accessibilityIgnoresInvertColors()
        .task(id: key) {
            image = ImageStore.shared.cached(key)
            if image == nil { image = await ImageStore.shared.load(key) }
        }
    }
}
#endif
