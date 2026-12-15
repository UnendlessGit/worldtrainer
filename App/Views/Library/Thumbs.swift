import ImageIO
import SwiftUI

/// Recording thumbnails, shrunk to the size they're shown at and kept in memory, so reopening a
/// folder or scrolling back doesn't decode the JPEGs again.
enum ThumbCache {
    private static let cache: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 2000; return c }()

    static func cached(_ url: URL, maxPixel: Int) -> NSImage? { cache.object(forKey: key(url, maxPixel)) }

    static func load(_ url: URL, maxPixel: Int) async -> NSImage? {
        if let hit = cached(url, maxPixel: maxPixel) { return hit }
        let img = await Task.detached(priority: .utility) { () -> NSImage? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceShouldCacheImmediately: true,
                  ] as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
        if let img { cache.setObject(img, forKey: key(url, maxPixel)) }
        return img
    }

    private static func key(_ url: URL, _ maxPixel: Int) -> NSString { "\(maxPixel)|\(url.path)" as NSString }
}

struct AsyncThumb: View {
    let url: URL
    /// Longest side to decode at, in pixels (about twice the shown size).
    var maxPixel = 160
    var radius: CGFloat = 6
    @State private var image: NSImage?
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.raised)
            // A cached thumbnail shows in the very first frame, with no placeholder flash.
            if let image = ThumbCache.cached(url, maxPixel: maxPixel) ?? image {
                Color.clear.overlay { Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill) }
            } else {
                Image(systemName: "film").font(.system(size: 11)).foregroundStyle(Theme.faint)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.white.opacity(0.06)))
        .task(id: url) {
            if let hit = ThumbCache.cached(url, maxPixel: maxPixel) { image = hit; return }
            let img = await ThumbCache.load(url, maxPixel: maxPixel)
            withAnimation(.easeOut(duration: 0.2)) { image = img }
        }
    }
}
