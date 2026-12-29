import AppKit
import CoreText
import UniformTypeIdentifiers

/// Text icons show a readable leading excerpt instead of shrinking a complete
/// document page. Reads and layout are bounded, and never run in a file view.
enum TextThumbnailRenderer {
    static let maxLayoutCharacters = 8_192

    struct Layout {
        let pageSize: NSSize
        let fontSize: CGFloat
        let padding: CGFloat
        let pixelWidth: Int
        let pixelHeight: Int
    }

    /// Whether this renderer draws the file, from its type alone.
    static func draws(_ item: FileItem) -> Bool {
        let pathExtension = item.url.pathExtension
        if let type = item.contentType ?? UTType(filenameExtension: pathExtension),
           [.plainText, .sourceCode, .json, .xml].contains(where: type.conforms(to:)) { return true }
        return ["md", "markdown", "yaml", "yml", "toml", "ini", "log"].contains(pathExtension.lowercased())
    }

    static func layout(size: CGFloat, scale: CGFloat) -> Layout {
        let height = size.isFinite ? min(1_024, max(1, size)) : 64
        let density = scale.isFinite ? min(4, max(1, scale)) : 1
        let page = NSSize(width: max(1, floor(height * 0.75)), height: height)
        let padding = max(3, floor(height / 16))
        return Layout(pageSize: page, fontSize: min(10, max(7, (height - 2 * padding) / 16)),
                      padding: padding, pixelWidth: Int(ceil(page.width * density)),
                      pixelHeight: Int(ceil(page.height * density)))
    }

    static func render(text: String, size: CGFloat, scale: CGFloat) -> NSImage? {
        let geometry = layout(size: size, scale: scale)
        guard let context = CGContext(data: nil, width: geometry.pixelWidth, height: geometry.pixelHeight,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: CGFloat(geometry.pixelWidth) / geometry.pageSize.width,
                        y: CGFloat(geometry.pixelHeight) / geometry.pageSize.height)
        context.setFillColor(CGColor(gray: 0.96, alpha: 1))
        context.fill(CGRect(origin: .zero, size: geometry.pageSize))
        context.setStrokeColor(CGColor(gray: 0.80, alpha: 1))
        context.setLineWidth(0.5)
        context.stroke(CGRect(origin: .zero, size: geometry.pageSize).insetBy(dx: 0.25, dy: 0.25))

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.tabStops = []
        paragraph.defaultTabInterval = geometry.fontSize * 2.4
        let font = CTFontCreateWithName("Menlo" as CFString, geometry.fontSize, nil)
        let excerpt = String(text.prefix(maxLayoutCharacters)).trimmingCharacters(in: .newlines)
        let attributed = NSAttributedString(string: excerpt, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.10, alpha: 1),
            .paragraphStyle: paragraph,
        ])
        let frameRect = CGRect(origin: .zero, size: geometry.pageSize).insetBy(dx: geometry.padding, dy: geometry.padding)
        if frameRect.width > 0, frameRect.height > 0 {
            let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0),
                                                CGPath(rect: frameRect, transform: nil), nil)
            context.saveGState()
            context.clip(to: frameRect)
            CTFrameDraw(frame, context)
            context.restoreGState()
        }
        guard let cgImage = context.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: geometry.pageSize)
    }
}
