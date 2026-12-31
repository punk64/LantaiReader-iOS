import CoreGraphics
import Foundation

struct ComicLayout: Codable, Equatable {
    var mode = 0
    var fit = 0
    var quality = 2
    var margin = 0
    var reverse = false
    var crop = false
    var color = false
    var pixels: Int { quality == 0 ? 720 : quality == 1 ? 1080 : 2048 }
    var inset: CGFloat { CGFloat(margin * 6) }

    func first(_ page: Int) -> Int {
        mode == 1 && page > 1 ? page - page % 2 : page
    }

    func turn(_ page: Int, _ step: Int, count: Int) -> Int {
        let current = first(page)
        let target = current + (mode == 1 && current > 1 ? 2 : 1) * step
        if step < 0 { return max(1, target) }
        return target <= count ? target : count
    }

    func trimmed(_ image: CGImage) -> CGImage {
        guard crop else { return image }
        let w = image.width
        let h = image.height
        guard w > 4, h > 4, w <= 4096, h <= 4096 else { return image }
        var bytes = [UInt8](repeating: 255, count: w * h)
        let bounds: CGRect? = bytes.withUnsafeMutableBytes { buffer in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            var minX = w
            var minY = h
            var maxX = 0
            var maxY = 0
            for y in 0..<h {
                for x in 0..<w where buffer[y * w + x] < 239 {
                    minX = min(x, minX)
                    maxX = max(x, maxX)
                    minY = min(y, minY)
                    maxY = max(y, maxY)
                }
            }
            guard minX < maxX, minY < maxY else { return nil }
            return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        }
        return bounds.flatMap(image.cropping(to:)) ?? image
    }
}

extension ComicLayout {
    func swipe(page: Int, count: Int, translation: CGSize, width: CGFloat,
               zoomed: Bool, released: Bool) -> (offset: CGFloat, target: Int) {
        let dx = translation.width
        guard mode == 3, !zoomed, width > 0, dx.isFinite,
            abs(dx) > abs(translation.height), (1...max(1, count)).contains(page)
        else { return (0, page) }
        let direction = (dx < 0 ? 1 : -1) * (reverse ? -1 : 1)
        let next = turn(page, direction, count: count)
        let offset = min(width, max(-width, dx))
        if !released {
            return (next == page ? offset * 0.16 : offset, page)
        }
        return (0, abs(dx) >= min(90, width * 0.23) ? next : page)
    }
}

extension ComicLayout {
    static func zoomRect(at point: CGPoint, viewport: CGSize, scale: CGFloat, content: CGSize? = nil) -> CGRect {
        guard scale.isFinite, scale > 1, viewport.width > 0, viewport.height > 0 else { return .zero }
        let size = CGSize(width: viewport.width / scale, height: viewport.height / scale)
        guard point.x.isFinite, point.y.isFinite, viewport.width.isFinite, viewport.height.isFinite else {
            return .zero
        }
        func origin(_ location: CGFloat, _ length: CGFloat, _ extent: CGFloat?) -> CGFloat {
            let start = location - length / 2
            guard let extent else { return start }
            if extent <= length { return (extent - length) / 2 }
            return max(0, min(start, extent - length))
        }
        return CGRect(x: origin(point.x, size.width, content?.width),
                      y: origin(point.y, size.height, content?.height), width: size.width, height: size.height)
    }
}
