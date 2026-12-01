import AppKit
import CoreImage
import CoreVideo
import MotoMirrorCore
import SwiftUI

/// The in-app mirror window for companion mode. scrcpy opens its own
/// window; the companion transport renders decoded frames here instead.
/// AppModel shows it while a companion mirror is running and hides it
/// when the mirror stops. Closing the window stops the mirror, the same
/// as closing scrcpy's window.
final class CompanionMirrorWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private weak var model: AppModel?

    init(model: AppModel) {
        self.model = model
        super.init()
        let view = MirrorView(model: model)
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 1200),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "MotoMirror — Companion"
        window.contentView = hosting
        window.delegate = self
        window.center()
        self.window = window
    }

    func show() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        window?.close()
        window = nil
    }

    func windowWillClose(_ notification: Notification) {
        // Closing the mirror window stops the mirror (like scrcpy).
        model?.stopMirroring()
    }
}

/// SwiftUI wrapper around the mirror view. Shows a lock banner while the
/// phone reports a locked screen.
struct MirrorView: View {
    @ObservedObject var model: AppModel
    @State private var isLocked = false

    var body: some View {
        VStack(spacing: 0) {
            if isLocked {
                Text("Phone locked — unlock it on the phone, or use Smart Lock with this Mac as a trusted device.")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .padding(8)
                    .frame(maxWidth: .infinity)
                    .background(Color.orange.opacity(0.2))
            }
            if let controller = model.companionController {
                CompanionMirrorNSViewRepresentable(model: model, controller: controller)
            } else {
                Text("No companion mirror running.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            // Poll the lock state while the window is open.
            while !Task.isCancelled {
                if let controller = model.companionController {
                    isLocked = await controller.isLocked()
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }
}

struct CompanionMirrorNSViewRepresentable: NSViewRepresentable {
    @ObservedObject var model: AppModel
    let controller: CompanionMirrorController

    func makeNSView(context: Context) -> CompanionMirrorNSView {
        let view = CompanionMirrorNSView()
        view.controller = controller
        return view
    }

    func updateNSView(_ nsView: CompanionMirrorNSView, context: Context) {
        nsView.controller = controller
        nsView.pixelBuffer = model.companionFrame
    }
}

/// Draws the latest decoded frame and forwards mouse/key input to the
/// phone. Flipped (y grows downward) so view coordinates match the
/// phone's top-left origin.
final class CompanionMirrorNSView: NSView {
    var controller: CompanionMirrorController?
    var pixelBuffer: CVPixelBuffer? {
        didSet { needsDisplay = true }
    }

    private lazy var ciContext = CIContext()
    private var dragStart: NSPoint?
    private var dragStartTime: Date?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        dirtyRect.fill()
        guard let pixelBuffer else { return }
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(image, from: image.extent) else { return }
        let frame = image.extent
        let scale = min(bounds.width / frame.width, bounds.height / frame.height)
        let drawRect = NSRect(
            x: (bounds.width - frame.width * scale) / 2,
            y: (bounds.height - frame.height * scale) / 2,
            width: frame.width * scale,
            height: frame.height * scale
        )
        NSGraphicsContext.current?.cgContext.draw(cgImage, in: drawRect)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        dragStart = convert(event.locationInWindow, from: nil)
        dragStartTime = Date()
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = dragStart, let startTime = dragStartTime else { return }
        let end = convert(event.locationInWindow, from: nil)
        dragStart = nil
        dragStartTime = nil
        let distance = hypot(end.x - start.x, end.y - start.y)
        let durationMS = max(50, Int(Date().timeIntervalSince(startTime) * 1000))
        Task {
            if distance < 10 {
                if let point = await self.phonePoint(from: start) {
                    try? await self.controller?.tap(x: point.x, y: point.y)
                }
            } else if let from = await self.phonePoint(from: start),
                      let to = await self.phonePoint(from: end) {
                try? await self.controller?.swipe(
                    x1: from.x, y1: from.y, x2: to.x, y2: to.y,
                    durationMS: min(durationMS, 10_000)
                )
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        // Backspace / Escape act as Back.
        switch event.keyCode {
        case 51, 53:
            Task { try? await self.controller?.key("BACK") }
            return
        default:
            break
        }
        // Typed text goes to the focused field. Newlines cannot be typed
        // (the companion protocol rejects them), so Return is ignored.
        guard let characters = event.characters, !characters.isEmpty,
              !characters.contains(where: { $0.isNewline })
        else { return }
        Task { try? await self.controller?.inputText(characters) }
    }

    /// Converts a view point to phone screen coordinates, accounting for
    /// the letterboxed frame. Returns nil when the point is outside the
    /// frame.
    private func phonePoint(from viewPoint: NSPoint) async -> (x: Int, y: Int)? {
        guard let screen = await controller?.screen(),
              let pixelBuffer
        else { return nil }
        let frameWidth = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let frameHeight = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        guard frameWidth > 0, frameHeight > 0, screen.width > 0, screen.height > 0 else { return nil }
        let scale = min(bounds.width / frameWidth, bounds.height / frameHeight)
        let drawWidth = frameWidth * scale
        let drawHeight = frameHeight * scale
        let offsetX = (bounds.width - drawWidth) / 2
        let offsetY = (bounds.height - drawHeight) / 2
        let inFrameX = viewPoint.x - offsetX
        let inFrameY = viewPoint.y - offsetY
        guard inFrameX >= 0, inFrameY >= 0, inFrameX <= drawWidth, inFrameY <= drawHeight else {
            return nil
        }
        let x = Int(inFrameX / drawWidth * CGFloat(screen.width))
        let y = Int(inFrameY / drawHeight * CGFloat(screen.height))
        return (x: x, y: y)
    }
}
