import SwiftUI

extension OCRStage {
    var step: Int? {
        switch self {
        case .recognizing: 1
        case .formatting: 2
        case .correcting: 3
        default: nil
        }
    }

    var message: String {
        switch self {
        case .recognizing: "Recognizing text…"
        case .formatting: "Formatting the draft…"
        case .correcting: "Draft copied. Checking with AI…"
        case .copied: "Text copied"
        case .corrected: "AI-corrected text copied"
        case .noText: "No text found. Try a larger area."
        case .recognitionFailed: "Couldn’t recognize text. Try again."
        case .copyFailed: "Couldn’t copy the text."
        case .changedClipboard: "Kept your newer clipboard item."
        case .correctionFailed: "AI check failed. Draft stays copied."
        }
    }

    var succeeded: Bool { self == .copied || self == .corrected }
}

private struct OCRStatusView: View {
    let stage: OCRStage
    let steps: Int

    var body: some View {
        HStack(spacing: 12) {
            if stage.step != nil {
                ProgressView().controlSize(.small).frame(width: 22)
            } else {
                Image(systemName: stage.succeeded ? "checkmark.circle.fill" : "info.circle.fill")
                    .font(.system(size: 19)).foregroundStyle(stage.succeeded ? .green : .orange).frame(width: 22)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(stage.message).font(.system(size: 13, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                    if let step = stage.step {
                        Text("\(step) of \(steps)").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                if let step = stage.step {
                    HStack(spacing: 4) {
                        ForEach(1...steps, id: \.self) { index in
                            Capsule().fill(index <= step ? Color.accentColor : Color.secondary.opacity(0.22))
                                .frame(height: 3)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(RoundedRectangle(cornerRadius: 16, style: .circular).strokeBorder(.primary.opacity(0.12)))
    }
}

// This panel stays on the display that supplied the crop without taking focus from the destination.
@MainActor
final class OCRNotification: NSPanel {
    private let host = NSHostingView(rootView: OCRStatusView(stage: .recognizing, steps: 3))
    private var dismissal: Task<Void, Never>?

    init() {
        let rect = CGRect(x: 0, y: 0, width: 334, height: 58)
        super.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Text OCR"
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        animationBehavior = .none
        level = .statusBar
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let glass = NSVisualEffectView(frame: rect)
        glass.material = .popover
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.maskImage = AssistantPanel.roundedMask(radius: 16)
        host.frame = rect
        host.autoresizingMask = [.width, .height]
        glass.addSubview(host)
        contentView = glass
    }

    func show(_ stage: OCRStage, on display: CGRect, usesAI: Bool) {
        dismissal?.cancel()
        let area = NSScreen.screens.first { $0.frame == display }?.visibleFrame ?? display
        setFrameOrigin(CGPoint(x: floor(area.midX - frame.width / 2), y: area.minY + 36))
        host.rootView = OCRStatusView(stage: stage, steps: usesAI ? 3 : 2)
        if !isVisible { orderFrontRegardless() }
        if stage.step == nil {
            dismissal = Task { [weak self] in
                try? await Task.sleep(for: .seconds(stage.succeeded ? 1.8 : 3.5))
                guard !Task.isCancelled else { return }
                self?.orderOut(nil)
            }
        }
    }

    func hide() {
        dismissal?.cancel()
        orderOut(nil)
    }
}
