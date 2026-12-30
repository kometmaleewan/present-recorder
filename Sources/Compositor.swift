import CoreImage
import CoreVideo
import Foundation

enum OverlayShape: Int { case circle = 0, rounded = 1 }
enum ScreenFit: Int { case fit = 0, fill = 1 }

/// ค่าการวางหน้ากล้องบนภาพหน้าจอ (พิกัดแบบ CoreImage: จุด 0,0 อยู่มุมซ้ายล่าง)
struct OverlaySettings {
    var visible = true
    var shape = OverlayShape.circle
    /// ความกว้างของกรอบหน้า เทียบกับความกว้างวิดีโอ
    var size: CGFloat = 0.18
    /// จุดกึ่งกลางแบบ 0...1 ค่าที่ชิดขอบจะถูกดันกลับเข้ามาในภาพอัตโนมัติ
    var center = CGPoint(x: 1, y: 0)
    var mirror = false
    var screenFit = ScreenFit.fit
}

/// รวมภาพหน้าจอกับภาพกล้องเป็นเฟรมเดียว ใช้เฟรมเดียวกันทั้งตัวอย่างและไฟล์ที่บันทึก
final class Compositor {
    static let canvas = CGSize(width: 1920, height: 1080)
    private static let margin: CGFloat = 32
    private static let border: CGFloat = 5

    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var pool: CVPixelBufferPool?

    init() {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(Self.canvas.width),
            kCVPixelBufferHeightKey as String: Int(Self.canvas.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
    }

    static func overlayRect(cameraAspect: CGFloat, settings: OverlaySettings) -> CGRect {
        let width = (canvas.width * settings.size).rounded()
        let height = settings.shape == .circle ? width : (width / max(cameraAspect, 0.1)).rounded()
        let inset = margin + border
        func clamp(_ value: CGFloat, _ half: CGFloat, _ limit: CGFloat) -> CGFloat {
            min(max(value, inset + half), limit - inset - half)
        }
        let x = clamp(settings.center.x * canvas.width, width / 2, canvas.width)
        let y = clamp(settings.center.y * canvas.height, height / 2, canvas.height)
        return CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
    }

    func compose(screen: CVPixelBuffer?, camera: CVPixelBuffer?, settings: OverlaySettings) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var output: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output)
        guard let output else { return nil }

        let frame = CGRect(origin: .zero, size: Self.canvas)
        var image = CIImage(color: .black).cropped(to: frame)

        if let screen {
            let source = CIImage(cvPixelBuffer: screen)
            let sx = frame.width / source.extent.width
            let sy = frame.height / source.extent.height
            let scale = settings.screenFit == .fill ? max(sx, sy) : min(sx, sy)
            image = place(source, scale: scale, centeredAt: CGPoint(x: frame.midX, y: frame.midY))
                .cropped(to: frame)
                .composited(over: image)
        }

        if let camera, settings.visible {
            var source = CIImage(cvPixelBuffer: camera)
            if settings.mirror {
                source = source.transformed(by: CGAffineTransform(scaleX: -1, y: 1)
                    .translatedBy(x: -source.extent.width, y: 0))
            }
            let rect = Self.overlayRect(cameraAspect: source.extent.width / source.extent.height,
                                        settings: settings)
            let scale = max(rect.width / source.extent.width, rect.height / source.extent.height)
            let face = place(source, scale: scale, centeredAt: CGPoint(x: rect.midX, y: rect.midY))
                .cropped(to: rect)
            let radius = settings.shape == .circle ? rect.width / 2 : 28

            let ringRect = rect.insetBy(dx: -Self.border, dy: -Self.border)
            image = mask(ringRect, radius: radius + Self.border, color: .white).composited(over: image)
            image = face.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: image,
                kCIInputMaskImageKey: mask(rect, radius: radius, color: .white),
            ]).cropped(to: frame)
        }

        context.render(image, to: output, bounds: frame, colorSpace: colorSpace)
        CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return output
    }

    private func place(_ image: CIImage, scale: CGFloat, centeredAt point: CGPoint) -> CIImage {
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return scaled.transformed(by: CGAffineTransform(translationX: point.x - scaled.extent.midX,
                                                        y: point.y - scaled.extent.midY))
    }

    private func mask(_ rect: CGRect, radius: CGFloat, color: CIColor) -> CIImage {
        CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
            "inputExtent": CIVector(cgRect: rect),
            "inputRadius": radius,
            "inputColor": color,
        ])!.outputImage!
    }
}
