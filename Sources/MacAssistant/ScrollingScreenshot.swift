import CoreGraphics
import Foundation

extension CGImage {
    // Selection and ScreenCaptureKit both use top-left display coordinates in points.
    func cropSelection(_ rect: CGRect, displaySize: CGSize) -> CGImage? {
        guard displaySize.width > 0, displaySize.height > 0 else { return nil }
        let pixels = rect.applying(CGAffineTransform(scaleX: CGFloat(width) / displaySize.width,
                                                     y: CGFloat(height) / displaySize.height)).integral
        // Detach the selected pixels so a small pin never retains an entire display.
        guard let crop = cropping(to: pixels),
              let context = Self.screenshotContext(width: crop.width, height: crop.height) else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        return context.makeImage()
    }

    static func screenshotContext(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
}

// Only the most recent viewport and the new strips are retained. Cropped CGImages
// share their parent's backing store, so copy each strip into its own context.
actor ScrollStitcher {
    enum Progress: Equatable {
        case unchanged, noOverlap, limitReached, added(Int)
    }

    private var previous: CGImage
    private var rows: [UInt8]
    private var pieces: [CGImage] = []
    private var finished = false
    private(set) var height: Int
    private let footer: Int
    private let maxHeight: Int
    private static let columns = 96

    init(_ image: CGImage) {
        previous = image
        height = image.height
        footer = image.height / 10
        maxHeight = min(30_000, 48_000_000 / image.width)
        rows = Self.samples(image)
    }

    // Compress horizontally only. Keeping every pixel row makes the seam exact on Retina displays.
    private static func samples(_ image: CGImage) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: columns * image.height)
        result.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: columns, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: columns,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: image.height))
        }
        return result
    }

    // Compare only pixels that changed in one of the two rows. This prevents
    // a fixed sidebar from outweighing the moving document beside it.
    private func displacement(_ next: [UInt8]) -> Int? {
        let h = previous.height
        let stride = Self.columns
        let minOverlap = max(24, h / 10)
        let maxShift = h - footer - minOverlap
        guard maxShift > 0 else { return nil }

        var firstChange = h, lastChange = -1
        for y in footer..<(h - footer) {
            var changed = 0
            for x in 3..<(stride - 3) {
                let i = y * stride + x
                if abs(Int(rows[i]) - Int(next[i])) > 4 { changed += 1 }
                if changed >= 3 {
                    firstChange = min(firstChange, y)
                    lastChange = y
                    break
                }
            }
        }
        // A hover, caret blink, or button highlight confined to one small band
        // should not advance the image or break an already matched capture.
        if lastChange - firstChange < h / 10 { return 0 }

        func error(_ offset: Int, coarse: Bool) -> Double {
            // Preserve the usual 10% margins when possible. A fast scroll may
            // leave only a thin band of common content between the two views.
            let margin = min(footer, (h - abs(offset) - minOverlap) / 2)
            var y = margin + max(0, -offset)
            let end = h - margin - max(0, offset)
            let step = coarse ? max(1, (end - y) / 56) : 1
            var mismatch = 0, motion = 0, evidence = 0
            while y < end {
                var x = 3
                while x < stride - 3 {
                    let i = y * stride + x, j = i + offset * stride
                    let change = max(abs(Int(rows[i]) - Int(next[i])), abs(Int(rows[j]) - Int(next[j])))
                    if change > 4 {
                        motion += min(40, change)
                        mismatch += min(40, abs(Int(rows[j]) - Int(next[i])))
                        evidence += 1
                    }
                    x += coarse ? 4 : 2
                }
                y += step
            }
            guard evidence >= (coarse ? 6 : 20) else { return .infinity }
            return Double(mismatch) / Double(motion)
        }

        var scores: [(Int, Double)] = []
        // A trackpad can bounce back at the bottom. Recognize a small reverse
        // shift as content already captured and keep the furthest matched frame.
        let reverse = min(h / 5, height - h)
        for shift in -reverse...maxShift where shift != 0 {
            let score = error(shift, coarse: true)
            if score < 0.5 { scores.append((shift, score)) }
        }
        let candidates = scores.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 < $1.1 }.prefix(8)
        var best = (offset: 0, score: 0.18)
        for (shift, _) in candidates {
            let score = error(shift, coarse: false)
            if (shift < 0 || shift > h * 3 / 5) && score > 0.10 { continue }
            if score < best.score { best = (shift, score) }
        }
        return best.offset == 0 ? nil : max(0, best.offset)
    }

    func append(_ image: CGImage) -> Progress {
        guard !finished else { return .limitReached }
        guard image.width == previous.width, image.height == previous.height else { return .noOverlap }
        let next = Self.samples(image)
        guard let delta = displacement(next) else { return .noOverlap }
        guard delta > 0 else { return .unchanged }
        guard height + delta <= maxHeight else { return .limitReached }
        let seam = image.height - footer
        guard let strip = copyRows(image, start: seam - delta, count: delta) else { return .limitReached }
        if pieces.isEmpty {
            guard let top = copyRows(previous, start: 0, count: seam) else { return .limitReached }
            pieces.append(top)
        }
        pieces.append(strip)
        height += delta
        rows = next
        previous = image
        return .added(height)
    }

    private func copyRows(_ image: CGImage, start: Int, count: Int) -> CGImage? {
        let region = CGRect(x: 0, y: start, width: image.width, height: count)
        guard let crop = image.cropping(to: region),
              let context = CGImage.screenshotContext(width: image.width, height: count) else { return nil }
        context.draw(crop, in: CGRect(origin: .zero, size: region.size))
        return context.makeImage()
    }

    func finish() -> CGImage? {
        finished = true
        rows.removeAll()
        guard !pieces.isEmpty else { return previous }
        guard let context = CGImage.screenshotContext(width: previous.width, height: height),
              let bottom = previous.cropping(to: CGRect(x: 0, y: previous.height - footer,
                                                       width: previous.width, height: footer)) else { return nil }
        // Draw from the bottom up so each strip can be released as the output
        // grows. Keeping the whole array here would hold two copies of a long page.
        context.draw(bottom, in: CGRect(x: 0, y: 0, width: bottom.width, height: bottom.height))
        var y = bottom.height
        while let piece = pieces.popLast() {
            context.draw(piece, in: CGRect(x: 0, y: y, width: piece.width, height: piece.height))
            y += piece.height
        }
        guard let result = context.makeImage() else { return nil }
        previous = result
        return result
    }
}
