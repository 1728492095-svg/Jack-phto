import Foundation
import CoreGraphics
import CoreML

struct MaskStroke {
    var points: [CGPoint]      // 图片像素坐标，左上角为原点
    var radius: Double
}

struct InpaintError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

// LaMa 模型（Apache-2.0，github.com/advimman/lama）
final class Inpainter {
    private let model: MLModel
    private let imageName: String
    private let maskName: String
    private let outputName: String
    private let imageConstraint: MLImageConstraint
    private let maskConstraint: MLImageConstraint

    init(url: URL) throws {
        let config = MLModelConfiguration()
        config.computeUnits = .all
        model = try MLModel(contentsOf: url, configuration: config)
        var image: (String, MLImageConstraint)?
        var mask: (String, MLImageConstraint)?
        for (name, d) in model.modelDescription.inputDescriptionsByName {
            guard let c = d.imageConstraint else { continue }
            if c.pixelFormatType == kCVPixelFormatType_OneComponent8 { mask = (name, c) } else { image = (name, c) }
        }
        let output = model.modelDescription.outputDescriptionsByName.first { $0.value.type == .image }
        guard let i = image, let m = mask, let o = output else {
            throw InpaintError(text: "模型格式不符：\(model.modelDescription)")
        }
        (imageName, imageConstraint) = i
        (maskName, maskConstraint) = m
        outputName = o.key
    }

    static func maskImage(_ strokes: [MaskStroke], rect: CGRect) -> CGImage {
        let w = Int(rect.width), h = Int(rect.height)
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        ctx.setStrokeColor(gray: 1, alpha: 1)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for s in strokes {
            guard let first = s.points.first else { continue }
            ctx.setLineWidth(CGFloat(s.radius * 2))
            ctx.move(to: first)
            for p in s.points { ctx.addLine(to: p) }
            ctx.strokePath()
        }
        return ctx.makeImage()!
    }

    // 涂抹区域周围取一个正方形，模型处理后只把涂抹处贴回原图
    static func cropRect(_ strokes: [MaskStroke], width: Int, height: Int) -> CGRect? {
        var box = CGRect.null
        for s in strokes {
            for p in s.points {
                box = box.union(CGRect(x: p.x - s.radius, y: p.y - s.radius, width: s.radius * 2, height: s.radius * 2))
            }
        }
        box = box.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        if box.isNull || box.isEmpty { return nil }
        let side = max(512, max(box.width, box.height) * 2)
        let w = min(side, CGFloat(width)).rounded(.down), h = min(side, CGFloat(height)).rounded(.down)
        let x = min(max(0, box.midX - w / 2), CGFloat(width) - w).rounded(.down)
        let y = min(max(0, box.midY - h / 2), CGFloat(height) - h).rounded(.down)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    func run(_ image: Bitmap, strokes: [MaskStroke]) throws -> Bitmap {
        guard let rect = Self.cropRect(strokes, width: image.width, height: image.height) else { return image }
        return try run(image, rect: rect, mask: Self.maskImage(strokes, rect: rect))
    }

    func run(_ image: Bitmap, selection: Mask) throws -> Bitmap {
        let grown = selection.feathered(6).map { $0 > 8 ? 255 : 0 }     // 向外扩一点，去掉残边
        guard let box = grown.bounds() else { return image }
        let strokes = [MaskStroke(points: [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY)], radius: 0)]
        guard let rect = Self.cropRect(strokes, width: image.width, height: image.height),
              let mask = grown.cgImage().cropping(to: rect) else { return image }
        return try run(image, rect: rect, mask: mask)
    }

    private func run(_ image: Bitmap, rect: CGRect, mask: CGImage) throws -> Bitmap {
        guard let crop = image.cgImage().cropping(to: rect) else { return image }
        let input = try MLDictionaryFeatureProvider(dictionary: [
            imageName: MLFeatureValue(cgImage: crop, constraint: imageConstraint, options: nil),
            maskName: MLFeatureValue(cgImage: mask, constraint: maskConstraint, options: nil)
        ])
        let prediction = try model.prediction(from: input)
        guard let buffer = prediction.featureValue(for: outputName)?.imageBufferValue else {
            throw InpaintError(text: "模型没有返回图片")
        }
        let filled = Bitmap(try Self.cgImage(buffer), width: crop.width, height: crop.height)
        let alpha = Self.feather(mask)

        var out = image
        for y in 0..<crop.height {
            for x in 0..<crop.width {
                let a = alpha[y * crop.width + x]
                if a <= 0 { continue }
                let i = ((y + Int(rect.minY)) * image.width + x + Int(rect.minX)) * 4
                let j = (y * crop.width + x) * 4
                for c in 0..<3 {
                    let old = Float(out.pixels[i + c])
                    out.pixels[i + c] = UInt8(old + (Float(filled.pixels[j + c]) - old) * a + 0.5)
                }
            }
        }
        return out
    }

    // 边缘做 4 像素过渡，避免接缝
    private static func feather(_ mask: CGImage) -> [Float] {
        let w = mask.width, h = mask.height
        let data = mask.dataProvider!.data! as Data
        let row = mask.bytesPerRow
        var a = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w { a[y * w + x] = Float(data[y * row + x]) / 255 } }
        var b = a
        let r = 4
        for y in 0..<h {
            for x in 0..<w {
                var sum: Float = 0
                for k in -r...r { sum += a[y * w + min(max(x + k, 0), w - 1)] }
                b[y * w + x] = sum / Float(r * 2 + 1)
            }
        }
        var c = b
        for y in 0..<h {
            for x in 0..<w {
                var sum: Float = 0
                for k in -r...r { sum += b[min(max(y + k, 0), h - 1) * w + x] }
                c[y * w + x] = sum / Float(r * 2 + 1)
            }
        }
        return c
    }

    private static func cgImage(_ buffer: CVPixelBuffer) throws -> CGImage {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              let base = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(data: base, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: Bitmap.space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let image = ctx.makeImage() else {
            throw InpaintError(text: "无法读取模型输出")
        }
        return image
    }
}
