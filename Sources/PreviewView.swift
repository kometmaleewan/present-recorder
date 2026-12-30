import AppKit
import CoreVideo

/// ตัวอย่างภาพที่จะถูกบันทึก ลากเมาส์เพื่อย้ายตำแหน่งหน้า
final class PreviewView: NSView {
    private let video = CALayer()
    private var current: CVPixelBuffer?
    /// ตำแหน่งแบบ 0...1 (จุด 0,0 มุมซ้ายล่าง)
    var onDrag: ((CGPoint) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        video.contentsGravity = .resizeAspect
        layer?.addSublayer(video)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = bounds
        CATransaction.commit()
    }

    func show(_ buffer: CVPixelBuffer) {
        guard window?.isMiniaturized != true,
              let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return }
        current = buffer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.contents = surface
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) { drag(event) }
    override func mouseDragged(with event: NSEvent) { drag(event) }

    private func drag(_ event: NSEvent) {
        let canvas = Compositor.canvas
        let scale = min(bounds.width / canvas.width, bounds.height / canvas.height)
        guard scale > 0 else { return }
        let size = CGSize(width: canvas.width * scale, height: canvas.height * scale)
        let origin = CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2)
        let point = convert(event.locationInWindow, from: nil)
        onDrag?(CGPoint(x: min(max((point.x - origin.x) / size.width, 0), 1),
                        y: min(max((point.y - origin.y) / size.height, 0), 1)))
    }
}
