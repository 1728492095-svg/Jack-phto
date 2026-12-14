import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import Photos

struct Stroke: Equatable {
    var points: [CGPoint]      // 0...1 相对坐标
    var color: Color
    var width: CGFloat         // 相对图片宽度
    var mosaic: Bool
}

struct EditState: Equatable {
    var exposure = 0.0, brightness = 0.0, contrast = 1.0, saturation = 1.0
    var warmth = 0.0, highlights = 1.0, shadows = 0.0, sharpness = 0.0, vignette = 0.0
    var effect: String? = nil
    var intensity = 1.0
    var turns = 0
    var mirrored = false
    var aspect = 0.0           // 0 = 原比例
    var text = ""
    var textSize = 0.08
    var textY = 0.85
    var textColor = Color.white
    var strokes: [Stroke] = []
}

final class Editor: ObservableObject {
    @Published var state = EditState() { didSet { if state != oldValue { render() } } }
    @Published var output: UIImage?
    @Published var message: String?

    private var full: CIImage?
    private var preview: CIImage?
    private var thumb: CIImage?
    private var history: [EditState] = []
    private var thumbs: [String: UIImage] = [:]
    private let context = CIContext()
    private let queue = DispatchQueue(label: "render")
    private var generation = 0

    // 系统里所有只需要一张输入图的滤镜
    static let effects: [String] = {
        let skip: Set<String> = [kCICategoryReduction, kCICategoryGeometryAdjustment,
                                 kCICategoryCompositeOperation, kCICategoryTransition]
        return CIFilter.filterNames(inCategory: kCICategoryBuiltIn).filter { name in
            guard let f = CIFilter(name: name), f.inputKeys.contains(kCIInputImageKey) else { return false }
            let cats = f.attributes[kCIAttributeFilterCategories] as? [String] ?? []
            if !skip.isDisjoint(with: cats) { return false }
            return !f.inputKeys.contains { key in
                guard key != kCIInputImageKey,
                      let a = f.attributes[key] as? [String: Any] else { return false }
                return a[kCIAttributeClass] as? String == "CIImage"
            }
        }.sorted()
    }()

    static func title(_ name: String) -> String {
        CIFilter.localizedName(forFilterName: name) ?? name
    }

    func load(_ data: Data) {
        guard let img = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            message = "无法读取这张图片"; return
        }
        full = Self.limit(img, 4096)
        preview = Self.limit(img, 1400)
        thumb = Self.limit(img, 160)
        thumbs = [:]
        history = []
        state = EditState()
        render()
    }

    private static func limit(_ img: CIImage, _ side: CGFloat) -> CIImage {
        let k = min(1, side / max(img.extent.width, img.extent.height))
        return normalize(img.transformed(by: CGAffineTransform(scaleX: k, y: k)))
    }

    private static func normalize(_ img: CIImage) -> CIImage {
        let e = img.extent
        let moved = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        return moved.cropped(to: CGRect(x: 0, y: 0, width: floor(e.width), height: floor(e.height)))
    }

    func checkpoint() {
        if history.last != state { history.append(state) }
        if history.count > 50 { history.removeFirst() }
    }

    func undo() {
        while let last = history.popLast() {
            if last != state { state = last; return }
        }
    }

    func reset() { checkpoint(); state = EditState() }

    private func apply(_ name: String, to img: CIImage) -> CIImage {
        guard let f = CIFilter(name: name) else { return img }
        f.setDefaults()
        f.setValue(img, forKey: kCIInputImageKey)
        let e = img.extent
        let k = max(e.width, e.height) / 1400
        if f.inputKeys.contains(kCIInputCenterKey),
           (f.attributes[kCIInputCenterKey] as? [String: Any])?[kCIAttributeClass] as? String == "CIVector" {
            f.setValue(CIVector(x: e.midX, y: e.midY), forKey: kCIInputCenterKey)
        }
        var scaled = [kCIInputRadiusKey, kCIInputWidthKey]
        if name.contains("Pixellate") { scaled.append(kCIInputScaleKey) }
        for key in scaled where f.inputKeys.contains(key) {
            if let v = f.value(forKey: key) as? NSNumber {
                f.setValue(v.doubleValue * Double(k), forKey: key)
            }
        }
        guard let out = f.outputImage, out.extent.intersects(e) else { return img }
        let white = CIImage(color: .white).cropped(to: e)
        return out.cropped(to: e).composited(over: white)
    }

    private func process(_ source: CIImage, _ s: EditState) -> CIImage {
        var img = source
        if s.mirrored { img = Self.normalize(img.oriented(.upMirrored)) }
        for _ in 0..<(s.turns % 4) { img = Self.normalize(img.oriented(.right)) }
        if s.aspect > 0 {
            let e = img.extent
            var w = e.width, h = e.width / s.aspect
            if h > e.height { h = e.height; w = h * s.aspect }
            img = Self.normalize(img.cropped(to: CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h)))
        }
        let e = img.extent

        let exp = CIFilter.exposureAdjust()
        exp.inputImage = img; exp.ev = Float(s.exposure); img = exp.outputImage ?? img

        let color = CIFilter.colorControls()
        color.inputImage = img
        color.brightness = Float(s.brightness)
        color.contrast = Float(s.contrast)
        color.saturation = Float(s.saturation)
        img = color.outputImage ?? img

        let temp = CIFilter.temperatureAndTint()
        temp.inputImage = img
        temp.neutral = CIVector(x: 6500 + s.warmth * 2500, y: 0)
        temp.targetNeutral = CIVector(x: 6500, y: 0)
        img = temp.outputImage ?? img

        let hs = CIFilter.highlightShadowAdjust()
        hs.inputImage = img
        hs.highlightAmount = Float(s.highlights)
        hs.shadowAmount = Float(s.shadows)
        img = (hs.outputImage ?? img).cropped(to: e)

        let sharp = CIFilter.sharpenLuminance()
        sharp.inputImage = img; sharp.sharpness = Float(s.sharpness)
        img = (sharp.outputImage ?? img).cropped(to: e)

        let vig = CIFilter.vignette()
        vig.inputImage = img
        vig.intensity = Float(s.vignette)
        vig.radius = 2
        img = (vig.outputImage ?? img).cropped(to: e)

        if let name = s.effect {
            let mix = CIFilter.dissolveTransition()
            mix.inputImage = img
            mix.targetImage = apply(name, to: img)
            mix.time = Float(s.intensity)
            img = (mix.outputImage ?? img).cropped(to: e)
        }
        return img
    }

    private func compose(_ source: CIImage, _ s: EditState) -> UIImage? {
        let img = process(source, s)
        guard let cg = context.createCGImage(img, from: img.extent) else { return nil }
        let base = UIImage(cgImage: cg)
        let size = base.size

        var blocks: UIImage?
        if s.strokes.contains(where: { $0.mosaic }) {
            let p = CIFilter.pixellate()
            p.inputImage = img.clampedToExtent()
            p.center = .zero
            p.scale = Float(max(size.width, size.height) / 50)
            if let o = p.outputImage, let c = context.createCGImage(o, from: img.extent) {
                blocks = UIImage(cgImage: c)
            }
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { r in
            base.draw(at: .zero)
            let g = r.cgContext
            for stroke in s.strokes {
                guard let first = stroke.points.first else { continue }
                let path = CGMutablePath()
                let at = { (p: CGPoint) in CGPoint(x: p.x * size.width, y: p.y * size.height) }
                path.move(to: at(first))
                stroke.points.forEach { path.addLine(to: at($0)) }
                g.saveGState()
                g.setLineWidth(stroke.width * size.width)
                g.setLineCap(.round)
                g.setLineJoin(.round)
                g.addPath(path)
                if stroke.mosaic {
                    g.replacePathWithStrokedPath()
                    g.clip()
                    blocks?.draw(at: .zero)
                } else {
                    g.setStrokeColor(UIColor(stroke.color).cgColor)
                    g.strokePath()
                }
                g.restoreGState()
            }
            if !s.text.isEmpty {
                let style = NSMutableParagraphStyle()
                style.alignment = .center
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.boldSystemFont(ofSize: size.width * s.textSize),
                    .foregroundColor: UIColor(s.textColor),
                    .paragraphStyle: style
                ]
                (s.text as NSString).draw(
                    in: CGRect(x: 0, y: size.height * s.textY, width: size.width, height: size.height),
                    withAttributes: attrs)
            }
        }
    }

    func render() {
        guard let preview else { return }
        generation += 1
        let id = generation, s = state
        queue.async {
            var latest = false
            DispatchQueue.main.sync { latest = id == self.generation }
            guard latest else { return }
            let result = self.compose(preview, s)
            DispatchQueue.main.async { if id == self.generation { self.output = result } }
        }
    }

    func thumbnail(_ name: String) -> UIImage? {
        if let t = thumbs[name] { return t }
        guard let thumb else { return nil }
        let img = apply(name, to: thumb)
        guard let cg = context.createCGImage(img, from: thumb.extent) else { return nil }
        let result = UIImage(cgImage: cg)
        thumbs[name] = result
        return result
    }

    func save() {
        guard let full else { return }
        let s = state
        message = "正在保存…"
        queue.async {
            guard let image = self.compose(full, s) else {
                DispatchQueue.main.async { self.message = "导出失败" }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }) { ok, _ in
                DispatchQueue.main.async { self.message = ok ? "已保存到相册" : "保存失败，请在设置里允许访问相册" }
            }
        }
    }
}
