import AppKit
import ImageIO

// MARK: - LinkImage

/// Link-card pictures, decoded at the size they're shown. Websites often
/// supply pictures thousands of pixels wide; a card is 300 points.
enum LinkImage {
    /// Recently shown ones, up to about 64 MB of decoded pictures.
    nonisolated(unsafe) private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()

    static func load(path: String, width: CGFloat, scale: CGFloat) async -> NSImage? {
        let key = "\(path)|\(Int(width * scale))" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let image = await Task.detached(priority: .userInitiated) { decode(path: path, pixelWidth: width * scale) }.value
        if let image {
            let pixels = image.representations.first.map { $0.pixelsWide * $0.pixelsHigh } ?? 0
            cache.setObject(image, forKey: key, cost: max(pixels, 1) * 4)
        }
        return image
    }

    /// The picture, no wider than `pixelWidth` (never enlarged).
    static func decode(path: String, pixelWidth: CGFloat) -> NSImage? {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var w = (info[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              var h = (info[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, w > 0, h > 0 else {
            return NSImage(contentsOfFile: path)      // a kind ImageIO can't size
        }
        // Stored sideways (a phone photo)? Then it's shown the other way up.
        if let turn = (info[kCGImagePropertyOrientation] as? NSNumber)?.intValue, turn >= 5 { swap(&w, &h) }
        // The limit applies to the longer side; a card only needs its width.
        // Very tall pictures are cropped, so they don't need every row either.
        let longest = min(max(w, h), max(w, h) * Double(pixelWidth) / w, 2_400)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(longest.rounded(.up)),
        ]
        guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return NSImage(contentsOfFile: path)
        }
        let image = NSImage(size: NSSize(width: small.width, height: small.height))
        image.addRepresentation(NSBitmapImageRep(cgImage: small))
        return image
    }
}
