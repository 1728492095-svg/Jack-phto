import Foundation
import CoreGraphics

// MARK: - 像素缓冲（第一行是图片顶部）
struct Bitmap {
    let width: Int
    let height: Int
    var pixels: [UInt8]

    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    static let info = CGImageAlphaInfo.premultipliedLast.rawValue

    init(_ image: CGImage, width: Int? = nil, height: Int? = nil) {
        let w = width ?? image.width, h = height ?? image.height
        self.width = w
        self.height = h
        var data = [UInt8](repeating: 0, count: w * h * 4)
        data.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: w * 4, space: Bitmap.space, bitmapInfo: Bitmap.info)!
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        pixels = data
    }

    func cgImage() -> CGImage {
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: Bitmap.space,
                       bitmapInfo: CGBitmapInfo(rawValue: Bitmap.info), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }

    // 双线性取样
    @inline(__always)
    func sample(_ x: Double, _ y: Double) -> (UInt8, UInt8, UInt8, UInt8) {
        let cx = min(max(x, 0), Double(width - 1)), cy = min(max(y, 0), Double(height - 1))
        let x0 = Int(cx), y0 = Int(cy)
        let x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
        let fx = cx - Double(x0), fy = cy - Double(y0)
        let a = (y0 * width + x0) * 4, b = (y0 * width + x1) * 4
        let c = (y1 * width + x0) * 4, d = (y1 * width + x1) * 4
        func mix(_ k: Int) -> UInt8 {
            let top = Double(pixels[a + k]) * (1 - fx) + Double(pixels[b + k]) * fx
            let bottom = Double(pixels[c + k]) * (1 - fx) + Double(pixels[d + k]) * fx
            return UInt8(top * (1 - fy) + bottom * fy + 0.5)
        }
        return (mix(0), mix(1), mix(2), mix(3))
    }

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = [UInt8](repeating: 0, count: width * height * 4)
    }

    // 整体平移，给仿制图章用：结果的 (x, y) 取自原图的 (x+dx, y+dy)
    func shifted(_ dx: Int, _ dy: Int) -> Bitmap {
        var out = self
        for y in 0..<height {
            let sy = min(max(y + dy, 0), height - 1)
            for x in 0..<width {
                let sx = min(max(x + dx, 0), width - 1)
                for c in 0..<4 { out.pixels[(y * width + x) * 4 + c] = pixels[(sy * width + sx) * 4 + c] }
            }
        }
        return out
    }

    func bounds(_ center: CGPoint, _ radius: Double) -> (xs: Range<Int>, ys: Range<Int>) {
        let x0 = max(0, min(width, Int(Double(center.x) - radius)))
        let x1 = max(x0, min(width, Int(Double(center.x) + radius) + 2))
        let y0 = max(0, min(height, Int(Double(center.y) - radius)))
        let y1 = max(y0, min(height, Int(Double(center.y) + radius) + 2))
        return (x0..<x1, y0..<y1)
    }
}

// MARK: - 变形
enum Warp {
    case push(center: CGPoint, delta: CGPoint, radius: Double)
    // amount > 0 放大，< 0 缩小
    case zoom(center: CGPoint, radius: Double, amount: Double, horizontalOnly: Bool)

    var circle: (CGPoint, Double) {
        switch self {
        case let .push(c, _, r): return (c, r)
        case let .zoom(c, r, _, _): return (c, r)
        }
    }

    // 输出像素 (x, y) 应该从原图哪里取色
    @inline(__always)
    func source(_ x: Double, _ y: Double) -> (Double, Double) {
        let (c, r) = circle
        let dx = x - Double(c.x), dy = y - Double(c.y)
        let d2 = dx * dx + dy * dy
        guard d2 < r * r else { return (x, y) }
        let t = 1 - d2 / (r * r)
        let w = t * t
        switch self {
        case let .push(_, delta, _):
            return (x - Double(delta.x) * w, y - Double(delta.y) * w)
        case let .zoom(_, _, amount, horizontalOnly):
            let f = 1 - amount * w
            return (Double(c.x) + dx * f, horizontalOnly ? y : Double(c.y) + dy * f)
        }
    }

    static func apply(_ warps: [Warp], to image: Bitmap) -> Bitmap {
        var out = image
        for warp in warps {
            // 只处理受影响区域；从后往前追溯，保证只取样一次
            let (c, r) = warp.circle
            let box = image.bounds(c, r)
            for y in box.ys {
                for x in box.xs {
                    var p = (Double(x), Double(y))
                    for w in warps.reversed() { p = w.source(p.0, p.1) }
                    let v = image.sample(p.0, p.1)
                    let i = (y * image.width + x) * 4
                    out.pixels[i] = v.0; out.pixels[i + 1] = v.1; out.pixels[i + 2] = v.2; out.pixels[i + 3] = v.3
                }
            }
        }
        return out
    }
}

// 手指液化：累积位移场，避免反复取样导致画面变糊
struct LiquifyStroke {
    let start: Bitmap
    var result: Bitmap
    private let step = 4
    private let cols: Int
    private let rows: Int
    private var dx: [Float]
    private var dy: [Float]

    init(_ image: Bitmap) {
        start = image
        result = image
        cols = image.width / 4 + 2
        rows = image.height / 4 + 2
        dx = [Float](repeating: 0, count: cols * rows)
        dy = dx
    }

    private func offset(_ x: Double, _ y: Double) -> (Double, Double) {
        let gx = min(max(x / Double(step), 0), Double(cols - 1))
        let gy = min(max(y / Double(step), 0), Double(rows - 1))
        let x0 = min(Int(gx), cols - 2), y0 = min(Int(gy), rows - 2)
        let fx = Float(gx - Double(x0)), fy = Float(gy - Double(y0))
        func mix(_ a: [Float]) -> Float {
            let i = y0 * cols + x0
            return (a[i] * (1 - fx) + a[i + 1] * fx) * (1 - fy)
                 + (a[i + cols] * (1 - fx) + a[i + cols + 1] * fx) * fy
        }
        return (Double(mix(dx)), Double(mix(dy)))
    }

    mutating func add(_ warp: Warp) {
        let (c, r) = warp.circle
        let gx0 = max(0, Int((Double(c.x) - r) / Double(step))), gx1 = min(cols - 1, Int((Double(c.x) + r) / Double(step)) + 1)
        let gy0 = max(0, Int((Double(c.y) - r) / Double(step))), gy1 = min(rows - 1, Int((Double(c.y) + r) / Double(step)) + 1)
        guard gx0 <= gx1, gy0 <= gy1 else { return }
        var changes: [(Int, Float, Float)] = []
        for gy in gy0...gy1 {
            for gx in gx0...gx1 {
                let x = Double(gx * step), y = Double(gy * step)
                let s = warp.source(x, y)
                if s.0 == x && s.1 == y { continue }
                let old = offset(s.0, s.1)
                changes.append((gy * cols + gx, Float(s.0 - x + old.0), Float(s.1 - y + old.1)))
            }
        }
        for (i, x, y) in changes { dx[i] = x; dy[i] = y }

        let box = start.bounds(c, r + Double(step * 2))
        for y in box.ys {
            for x in box.xs {
                let o = offset(Double(x), Double(y))
                let v = start.sample(Double(x) + o.0, Double(y) + o.1)
                let i = (y * start.width + x) * 4
                result.pixels[i] = v.0; result.pixels[i + 1] = v.1; result.pixels[i + 2] = v.2; result.pixels[i + 3] = v.3
            }
        }
    }
}

// MARK: - 局部涂抹（磨皮、美白、提亮、加深、马赛克、画笔、还原）
struct PaintStroke {
    let start: Bitmap
    let target: Bitmap
    var result: Bitmap
    let strength: Float
    let keepEdges: Bool        // 磨皮时保留五官边缘
    var limit: Mask?           // 有选区时只能画在选区里
    private var coverage: [Float]

    init(start: Bitmap, target: Bitmap, strength: Float, keepEdges: Bool) {
        self.start = start
        self.target = target
        self.result = start
        self.strength = strength
        self.keepEdges = keepEdges
        coverage = [Float](repeating: 0, count: start.width * start.height)
    }

    mutating func blend(_ index: Int, _ amount: Float) {
        guard amount > coverage[index] else { return }
        coverage[index] = amount
        let i = index * 4
        var k = amount
        if let limit { k *= Float(limit.data[index]) / 255 }
        if keepEdges {
            var diff: Float = 0
            for c in 0..<3 { diff += abs(Float(target.pixels[i + c]) - Float(start.pixels[i + c])) }
            k *= max(0, 1 - diff / 120)
        }
        for c in 0..<4 {
            let a = Float(start.pixels[i + c]), b = Float(target.pixels[i + c])
            result.pixels[i + c] = UInt8(a + (b - a) * k + 0.5)
        }
    }

    mutating func dab(_ center: CGPoint, radius: Double) {
        let box = start.bounds(center, radius)
        for y in box.ys {
            for x in box.xs {
                let ex = Double(x) - Double(center.x), ey = Double(y) - Double(center.y)
                let d = (ex * ex + ey * ey).squareRoot() / radius
                if d >= 1 { continue }
                let t = min(1, (1 - d) * 2)          // 外圈一半做羽化
                blend(y * start.width + x, strength * Float(t * t * (3 - 2 * t)))
            }
        }
    }
}
