import Foundation
import CoreGraphics

enum Blend: String, CaseIterable {
    case normal = "正常", multiply = "正片叠底", screen = "滤色", overlay = "叠加", soft = "柔光"
    case hard = "强光", darken = "变暗", lighten = "变亮", dodge = "颜色减淡", burn = "颜色加深"
    case difference = "差值", color = "颜色", luminosity = "明度"

    var mode: CGBlendMode {
        switch self {
        case .normal: return .normal
        case .multiply: return .multiply
        case .screen: return .screen
        case .overlay: return .overlay
        case .soft: return .softLight
        case .hard: return .hardLight
        case .darken: return .darken
        case .lighten: return .lighten
        case .dodge: return .colorDodge
        case .burn: return .colorBurn
        case .difference: return .difference
        case .color: return .color
        case .luminosity: return .luminosity
        }
    }
}

struct Layer: Identifiable, Equatable {
    var id = UUID()
    var name: String
    var image: CGImage
    var center: CGPoint          // 画布像素，左上角原点
    var scale: CGFloat = 1
    var rotation: CGFloat = 0    // 弧度，顺时针
    var opacity = 1.0
    var blend = Blend.normal
    var visible = true
    var text: String? = nil      // 文字图层可以重新编辑
    var textColor: [CGFloat] = [1, 1, 1]

    static func == (a: Layer, b: Layer) -> Bool {
        a.id == b.id && a.name == b.name && a.image === b.image && a.center == b.center && a.scale == b.scale
            && a.rotation == b.rotation && a.opacity == b.opacity && a.blend == b.blend
            && a.visible == b.visible && a.text == b.text && a.textColor == b.textColor
    }

    private var transform: CGAffineTransform {
        CGAffineTransform(translationX: center.x, y: center.y).rotated(by: rotation).scaledBy(x: scale, y: scale)
    }

    // 画布坐标换成图层自身的像素坐标
    func local(_ p: CGPoint) -> CGPoint {
        let q = p.applying(transform.inverted())
        return CGPoint(x: q.x + CGFloat(image.width) / 2, y: q.y + CGFloat(image.height) / 2)
    }

    var corners: [CGPoint] {
        let w = CGFloat(image.width) / 2, h = CGFloat(image.height) / 2
        return [CGPoint(x: -w, y: -h), CGPoint(x: w, y: -h), CGPoint(x: w, y: h), CGPoint(x: -w, y: h)]
            .map { $0.applying(transform) }
    }

    static func flatten(_ base: CGImage, _ layers: [Layer]) -> CGImage {
        if !layers.contains(where: { $0.visible }) { return base }
        let w = base.width, h = base.height
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: Bitmap.space, bitmapInfo: Bitmap.info)!
        ctx.interpolationQuality = .high
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        for layer in layers where layer.visible {
            ctx.saveGState()
            ctx.setAlpha(CGFloat(layer.opacity))
            ctx.setBlendMode(layer.blend.mode)
            ctx.concatenate(layer.transform)
            ctx.scaleBy(x: 1, y: -1)
            let lw = CGFloat(layer.image.width), lh = CGFloat(layer.image.height)
            ctx.draw(layer.image, in: CGRect(x: -lw / 2, y: -lh / 2, width: lw, height: lh))
            ctx.restoreGState()
        }
        return ctx.makeImage()!
    }
}
