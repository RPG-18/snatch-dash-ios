import CoreGraphics
import CoreText
import CoreVideo
import Foundation

enum DashFrameDrawing {
    static func bitmapInfo(_ alpha: CGImageAlphaInfo) -> UInt32 {
        CGBitmapInfo.byteOrder32Little.rawValue | alpha.rawValue
    }

    static func text(_ text: String, size: CGFloat) -> CTLine {
        CTLineCreateWithAttributedString(
            NSAttributedString(
                string: text,
                attributes: [
                    NSAttributedString.Key(rawValue: kCTFontAttributeName as String):
                        CTFontCreateWithName("Menlo-Bold" as CFString, size, nil),
                    NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String):
                        CGColor(gray: 1, alpha: 1),
                ]
            ) as CFAttributedString
        )
    }

    static func withContext(_ buffer: CVPixelBuffer, draw: (CGContext, UnsafeMutableRawPointer) -> Void) throws {
        let error = DashVideoError.invalidOutput("Не удалось подготовить буфер изображения")
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw error }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
            let context = CGContext(
                data: base, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo(.premultipliedFirst)
            )
        else { throw error }
        draw(context, base)
    }
}
