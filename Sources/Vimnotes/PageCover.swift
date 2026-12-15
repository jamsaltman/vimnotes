import AppKit
import ImageIO

/// Decode just the display-sized photo off the input and redraw paths.
enum PageCover {
    static let nightService = "sample:night-service"
    @MainActor private static let cache: NSCache<NSString, NSImage> = {
        let images = NSCache<NSString, NSImage>()
        images.totalCostLimit = 48 * 1024 * 1024
        return images
    }()

    static func fileURL(for key: String) -> URL? {
        if key == nightService {
            return Bundle.main.url(forResource: "NightService", withExtension: "png")
                ?? Bundle.module.url(forResource: "NightService", withExtension: "png")
        }
        return key.hasPrefix("/") ? URL(fileURLWithPath: key) : nil
    }

    @MainActor
    static func image(for key: String) async -> NSImage? {
        if let cached = cache.object(forKey: key as NSString) { return cached }
        guard let url = fileURL(for: key) else { return nil }
        let decoded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1700,
                kCGImageSourceShouldCacheImmediately: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
        guard let decoded else { return nil }
        let image = NSImage(cgImage: decoded, size: CGSize(width: decoded.width, height: decoded.height))
        cache.setObject(image, forKey: key as NSString, cost: decoded.bytesPerRow * decoded.height)
        return image
    }
    @MainActor static func draw(_ image: NSImage, in rect: CGRect) {
        let scale = max(rect.width / image.size.width, rect.height / image.size.height)
        let crop = NSRect(x: (image.size.width - rect.width / scale) / 2,
                          y: (image.size.height - rect.height / scale) / 2,
                          width: rect.width / scale, height: rect.height / scale)
        image.draw(in: rect, from: crop, operation: .sourceOver, fraction: 1, respectFlipped: true,
                   hints: [.interpolation: NSImageInterpolation.high])
        NSGradient(starting: NSColor.black.withAlphaComponent(0.51), ending: .clear)?.draw(in: rect, angle: 0)
        NSGradient(starting: .clear, ending: NSColor.black.withAlphaComponent(0.54))?
            .draw(from: CGPoint(x: rect.midX, y: rect.midY), to: CGPoint(x: rect.midX, y: rect.maxY), options: [])
    }
}
