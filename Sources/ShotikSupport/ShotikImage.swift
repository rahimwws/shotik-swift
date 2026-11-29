// Attachment preparation: every picked image is downscaled to at most 2048 px on the long edge and encoded as JPEG at
// quality 0.8 with ImageIO (no UIKit, so it is tested on macOS), then written to Caches so the send queue can survive a
// restart. Call off the main thread.

import Foundation
import ImageIO
import ShotikCore

public enum ShotikImage {
    public static func jpeg(_ data: Data, maxPixel: Int = 2048, quality: Double = 0.8) -> (data: Data, width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        else { return nil }
        let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, min(maxPixel, max(w, h))),
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return (out as Data, img.width, img.height)
    }

    // Downscale, encode and keep the file for the send queue.
    public static func attachment(from data: Data, name: String = "photo.jpg") -> LocalAttachment? {
        guard let j = jpeg(data) else { return nil }
        let dir = directory()
        let url = dir.appendingPathComponent(ShotikID.make("img_") + ".jpg")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try j.data.write(to: url, options: .atomic)
        } catch {
            return nil
        }
        return LocalAttachment(uri: url.absoluteString, type: "image/jpeg", name: name, width: j.width, height: j.height)
    }

    // Files older than a week are no longer on any queue.
    public static func sweep(olderThan seconds: TimeInterval = 7 * 86_400) {
        let fm = FileManager.default
        let dir = directory()
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for f in files {
            let at = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            if Date().timeIntervalSince(at) > seconds { try? fm.removeItem(at: f) }
        }
    }

    static func directory() -> URL {
        (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory()))
            .appendingPathComponent("ai.shotik.sdk/attachments", isDirectory: true)
    }
}
