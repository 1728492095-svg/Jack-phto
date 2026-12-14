import Foundation
import CoreGraphics
import CoreImage
import Vision

enum Combine: String, CaseIterable { case replace = "新建", add = "添加", subtract = "减去" }

// 选区：每个像素 0...255。用 class，撤销记录里只保存引用
final class Mask {
    let width: Int
    let height: Int
    let data: [UInt8]

    init(width: Int, height: Int, data: [UInt8]) {
        self.width = width
        self.height = height
        self.data = data
    }

    func map(_ f: (UInt8) -> UInt8) -> Mask { Mask(width: width, height: height, data: data.map(f)) }
    func inverted() -> Mask { map { 255 - $0 } }

    func combined(with other: Mask, _ mode: Combine) -> Mask {
        guard other.width == width, other.height == height, mode != .replace else { return other }
        var out = data
        for i in 0..<out.count {
            out[i] = mode == .add ? max(out[i], other.data[i]) : min(out[i], 255 - other.data[i])
        }
        return Mask(width: width, height: height, data: out)
    }

    // 路径坐标：图片像素，左上角原点
    static func path(_ path: CGPath, width: Int, height: Int, lineWidth: CGFloat = 0) -> Mask {
        var data = [UInt8](repeating: 0, count: width * height)
        data.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            ctx.addPath(path)
            if lineWidth > 0 {
                ctx.setStrokeColor(gray: 1, alpha: 1)
                ctx.setLineWidth(lineWidth)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                ctx.strokePath()
            } else {
                ctx.setFillColor(gray: 1, alpha: 1)
                ctx.fillPath()
            }
        }
        return Mask(width: width, height: height, data: data)
    }

    // 魔棒：从点击处扩散到颜色相近的相连区域
    static func wand(_ image: Bitmap, at point: CGPoint, tolerance: Int) -> Mask {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h)
        let start = min(max(Int(point.y), 0), h - 1) * w + min(max(Int(point.x), 0), w - 1)
        let seed = (0..<4).map { Int(image.pixels[start * 4 + $0]) }
        var stack = [start]
        data[start] = 255
        while let i = stack.popLast() {
            let x = i % w, y = i / w
            func visit(_ j: Int) {
                if data[j] != 0 { return }
                for c in 0..<4 where abs(Int(image.pixels[j * 4 + c]) - seed[c]) > tolerance { return }
                data[j] = 255
                stack.append(j)
            }
            if x > 0 { visit(i - 1) }
            if x < w - 1 { visit(i + 1) }
            if y > 0 { visit(i - w) }
            if y < h - 1 { visit(i + w) }
        }
        return Mask(width: w, height: h, data: data)
    }

    // AI 主体识别（系统自带的抠图模型）
    static func subject(_ image: CGImage) -> Mask? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        guard let result = request.results?.first,
              let buffer = try? result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
        else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard w == image.width, h == image.height,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent32Float,
              let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let row = CVPixelBufferGetBytesPerRow(buffer)
        var data = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            let line = base.advanced(by: y * row).assumingMemoryBound(to: Float.self)
            for x in 0..<w { data[y * w + x] = UInt8(min(max(line[x], 0), 1) * 255) }
        }
        return Mask(width: w, height: h, data: data)
    }

    // 羽化：两个方向的滑动平均
    func feathered(_ radius: Int) -> Mask {
        if radius < 1 { return self }
        var out = data
        func blur(count: Int, lines: Int, step: Int, lineStep: Int) {
            var line = [Int](repeating: 0, count: count)
            for l in 0..<lines {
                for i in 0..<count { line[i] = Int(out[l * lineStep + i * step]) }
                var sum = 0
                for k in -radius...radius { sum += line[min(max(k, 0), count - 1)] }
                for i in 0..<count {
                    out[l * lineStep + i * step] = UInt8(sum / (radius * 2 + 1))
                    sum += line[min(i + radius + 1, count - 1)] - line[max(i - radius, 0)]
                }
            }
        }
        blur(count: width, lines: height, step: 1, lineStep: width)
        blur(count: height, lines: width, step: width, lineStep: 1)
        return Mask(width: width, height: height, data: out)
    }

    func bounds() -> CGRect? {
        var x0 = width, x1 = -1, y0 = height, y1 = -1
        for y in 0..<height {
            for x in 0..<width where data[y * width + x] > 8 {
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
            }
        }
        if x1 < 0 { return nil }
        return CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    // 选区内换成 target
    func blend(_ base: Bitmap, _ target: Bitmap) -> Bitmap {
        var out = base
        for i in 0..<data.count where data[i] > 0 {
            let k = Int(data[i])
            for c in 0..<4 {
                let a = Int(base.pixels[i * 4 + c]), b = Int(target.pixels[i * 4 + c])
                out.pixels[i * 4 + c] = UInt8((a * (255 - k) + b * k) / 255)
            }
        }
        return out
    }

    // 只留下选区内的像素（预乘透明度）
    func cut(_ image: Bitmap) -> Bitmap {
        blend(Bitmap(width: image.width, height: image.height), image)
    }

    func cgImage() -> CGImage {
        CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                provider: CGDataProvider(data: Data(data) as CFData)!, decode: nil,
                shouldInterpolate: true, intent: .defaultIntent)!
    }

    // 屏幕上显示用的蓝色蒙层（缩小后生成，速度快）
    func overlay() -> CGImage {
        let k = min(1, 1024 / Double(max(width, height)))
        let w = max(1, Int(Double(width) * k)), h = max(1, Int(Double(height) * k))
        var out = Bitmap(width: w, height: h)
        for y in 0..<h {
            for x in 0..<w {
                let a = Int(data[min(height - 1, Int(Double(y) / k)) * width + min(width - 1, Int(Double(x) / k))]) * 120 / 255
                let i = (y * w + x) * 4
                out.pixels[i + 1] = UInt8(a * 2 / 5)
                out.pixels[i + 2] = UInt8(a)
                out.pixels[i + 3] = UInt8(a)
            }
        }
        return out.cgImage()
    }
}
