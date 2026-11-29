import AppKit
import QuartzCore

@MainActor
class StreamingLayoutManager: NSLayoutManager {
    private struct Fade {
        let range: NSRange
        let start: CFTimeInterval
    }

    private static let fadeDuration: CFTimeInterval = 0.22
    private var pendingStart: Int?
    private var fades: [Fade] = []
    private var fadeTask: Task<Void, Never>?

    var revealedLength: Int { min(pendingStart ?? Int.max, textStorage?.length ?? 0) }

    func revealLines(from start: Int, includeLastLine: Bool) {
        guard let storage = textStorage, let container = textContainers.first,
              start < storage.length else {
            pendingStart = nil
            return
        }
        let suffix = NSRange(location: start, length: storage.length - start)
        ensureLayout(for: container)
        let glyphs = glyphRange(forCharacterRange: suffix, actualCharacterRange: nil)
        var next = start
        var lines: [NSRange] = []
        enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, line, stop in
            let characters = self.characterRange(forGlyphRange: line, actualGlyphRange: nil)
            let end = min(NSMaxRange(characters), storage.length)
            if end == storage.length && !includeLastLine {
                stop.pointee = true
                return
            }
            guard end > next else { return }
            lines.append(NSRange(location: next, length: end - next))
            next = end
        }
        if includeLastLine, next < storage.length {
            lines.append(NSRange(location: next, length: storage.length - next))
            next = storage.length
        }
        pendingStart = next < storage.length ? next : nil

        let now = CACurrentMediaTime()
        let interval = min(0.047, 0.68 / Double(max(lines.count, 1)))
        let firstStart = max(now, (fades.last?.start ?? now - interval) + interval)
        for (index, line) in lines.enumerated() {
            fades.append(Fade(range: line, start: firstStart + Double(index) * interval))
        }
        invalidateDisplay(forCharacterRange: suffix)
        guard fadeTask == nil, !fades.isEmpty else { return }
        fadeTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled, let self, self.advanceFades() else { return }
            }
        }
    }

    func finishFading() {
        let start = fades.first?.range.location ?? pendingStart
        pendingStart = nil
        fades.removeAll()
        fadeTask?.cancel()
        fadeTask = nil
        if let start, let length = textStorage?.length, start < length {
            invalidateDisplay(forCharacterRange: NSRange(location: start, length: length - start))
        }
    }

    override func drawGlyphs(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
        guard pendingStart != nil || !fades.isEmpty else {
            super.drawGlyphs(forGlyphRange: glyphs, at: origin)
            return
        }
        let end = pendingStart.map { min(NSMaxRange(glyphs), glyphIndexForCharacter(at: $0)) } ?? NSMaxRange(glyphs)
        guard glyphs.location < end else { return }
        var drawnTo = glyphs.location
        let visible = NSRange(location: glyphs.location, length: end - glyphs.location)
        let now = CACurrentMediaTime()
        for fade in fades {
            let fading = NSIntersectionRange(visible, glyphRange(forCharacterRange: fade.range, actualCharacterRange: nil))
            guard fading.length > 0 else { continue }
            if fading.location > drawnTo {
                super.drawGlyphs(forGlyphRange: NSRange(location: drawnTo, length: fading.location - drawnTo), at: origin)
            }
            let progress = min(max((now - fade.start) / Self.fadeDuration, 0), 1)
            if progress > 0 {
                drawFadingGlyphs(fading, at: origin, opacity: progress * (2 - progress))
            }
            drawnTo = NSMaxRange(fading)
        }
        if drawnTo < end {
            super.drawGlyphs(forGlyphRange: NSRange(location: drawnTo, length: end - drawnTo), at: origin)
        }
    }

    private func drawFadingGlyphs(_ glyphs: NSRange, at origin: NSPoint, opacity: CGFloat) {
        if opacity == 1 || NSGraphicsContext.current == nil {
            super.drawGlyphs(forGlyphRange: glyphs, at: origin)
            return
        }
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.setAlpha(opacity)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        super.drawGlyphs(forGlyphRange: glyphs, at: origin)
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private func advanceFades() -> Bool {
        guard let first = fades.first, let last = fades.last else {
            fadeTask = nil
            return false
        }
        let now = CACurrentMediaTime()
        let settled = fades.prefix { now - $0.start >= Self.fadeDuration }.count
        fades.removeFirst(settled)
        invalidateDisplay(forCharacterRange: NSRange(location: first.range.location,
                                                     length: NSMaxRange(last.range) - first.range.location))
        if fades.isEmpty { fadeTask = nil }
        return !fades.isEmpty
    }
}
