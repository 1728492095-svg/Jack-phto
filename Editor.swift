import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import Photos

struct EditState: Equatable {
    var base: CGImage?         // 已经写入像素的修改
    var pristine: CGImage?     // 只做过裁剪旋转的原图，给“还原笔”和“对比”用
    var exposure = 0.0, brightness = 0.0, contrast = 1.0, saturation = 1.0
    var warmth = 0.0, highlights = 1.0, shadows = 0.0, sharpness = 0.0, vignette = 0.0
    var face = FaceParams()
    var effect: String? = nil
    var intensity = 1.0
    var text = ""
    var textSize = 0.08
    var textY = 0.85
    var textColor = Color.white
}

enum Brush: String, CaseIterable {
    case liquify = "液化", bloat = "膨胀", pinch = "收缩", smooth = "磨皮", white = "美白"
    case lighten = "提亮", darken = "加深", mosaic = "马赛克", paint = "画笔", restore = "还原笔"
}

final class Editor: ObservableObject {
    @Published var state = EditState() { didSet { if state != oldValue { render() } } }
    @Published var output: CGImage?
    @Published var message: String?
    @Published var busy = false
    @Published var comparing = false
    @Published var maskStrokes: [MaskStroke] = []
    @Published var faceCount: Int?

    private var original: CGImage?
    private var history: [EditState] = []
    private var thumb: CIImage?
    private var thumbs: [String: UIImage] = [:]
    let context = CIContext()
    private let queue = DispatchQueue(label: "render")
    private var rendering = false
    private var dirty = false
    private var faceCache: (image: CGImage, faces: [Face])?        // 只在 queue 上访问
    private var retouchCache: (image: CGImage, params: FaceParams, result: CGImage)?
    private var inpainter: Inpainter?

    private var liquify: LiquifyStroke?
    private var painting: PaintStroke?
    private var lastPoint = CGPoint.zero
    private var activeBrush: Brush?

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

    // MARK: 打开和撤销

    func load(_ data: Data) {
        guard let img = CIImage(data: data, options: [.applyOrientationProperty: true]),
              let cg = cgImage(Self.limit(img, 2560)) else {
            message = "无法读取这张图片"; return
        }
        original = cg
        thumb = Self.limit(img, 160)
        thumbs = [:]
        history = []
        maskStrokes = []
        faceCount = nil
        var s = EditState()
        s.base = cg
        s.pristine = cg
        state = s
    }

    private func cgImage(_ img: CIImage) -> CGImage? {
        context.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: Bitmap.space)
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
        if history.count > 12 { history.removeFirst() }    // 图片较大，只保留 12 步
    }

    func undo() {
        if !maskStrokes.isEmpty { maskStrokes.removeLast(); return }
        while let last = history.popLast() {
            if last != state { state = last; return }
        }
    }

    func reset() {
        checkpoint()
        maskStrokes = []
        var s = EditState()
        s.base = original
        s.pristine = original
        state = s
    }

    // MARK: 裁剪旋转

    func transform(aspect: Double? = nil, rotate: Bool = false, mirror: Bool = false) {
        guard state.base != nil else { return }
        checkpoint()
        bakeFace()
        maskStrokes = []
        func change(_ image: CGImage) -> CGImage {
            var img = CIImage(cgImage: image)
            if mirror { img = Self.normalize(img.oriented(.upMirrored)) }
            if rotate { img = Self.normalize(img.oriented(.right)) }
            if let aspect {
                let e = img.extent
                var w = e.width, h = e.width / aspect
                if h > e.height { h = e.height; w = h * aspect }
                img = Self.normalize(img.cropped(to: CGRect(x: floor(e.midX - w / 2), y: floor(e.midY - h / 2),
                                                            width: floor(w), height: floor(h))))
            }
            return cgImage(img) ?? image
        }
        var s = state
        s.base = change(s.base!)
        s.pristine = change(s.pristine!)
        state = s
    }

    // MARK: 面部

    private func faces(_ image: CGImage) -> [Face] {
        if let c = faceCache, c.image === image { return c.faces }
        let found = Face.detect(image)
        faceCache = (image, found)
        DispatchQueue.main.async { self.faceCount = found.count }
        return found
    }

    private func retouched(_ s: EditState) -> CGImage? {
        guard let base = s.base else { return nil }
        if s.face.isZero { return base }
        if let c = retouchCache, c.image === base, c.params == s.face { return c.result }
        let result = Face.retouch(base, faces: faces(base), params: s.face, context: context)
        retouchCache = (base, s.face, result)
        return result
    }

    func detectFaces() {
        guard let base = state.base else { return }
        queue.async { _ = self.faces(base) }
    }

    // 用画笔前把面部调整写入像素，避免坐标错位
    private func bakeFace() {
        if state.face.isZero { return }
        var s = state
        queue.sync { s.base = retouched(s) }
        s.face = FaceParams()
        state = s
    }

    // MARK: 手指画笔（坐标都是图片像素）

    func beginStroke(_ brush: Brush, at p: CGPoint, radius: Double, strength: Double, color: Color) {
        guard state.base != nil else { return }
        checkpoint()
        bakeFace()
        guard let base = state.base else { return }
        let start = Bitmap(base)
        activeBrush = brush
        lastPoint = p
        switch brush {
        case .liquify, .bloat, .pinch:
            liquify = LiquifyStroke(start)
        default:
            let source = CIImage(cgImage: base)
            let side = Double(max(base.width, base.height))
            var target = start
            var effect: CIImage?
            switch brush {
            case .smooth:
                effect = source.clampedToExtent().applyingGaussianBlur(sigma: side / 220)
            case .white:
                effect = source.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.45])
                    .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.75])
            case .lighten:
                effect = source.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.7])
            case .darken:
                effect = source.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -0.7])
            case .mosaic:
                effect = source.clampedToExtent().applyingFilter("CIPixellate", parameters: [
                    kCIInputScaleKey: side / 50, kCIInputCenterKey: CIVector(x: 0, y: 0)])
            case .paint:
                effect = CIImage(color: CIColor(color: UIColor(color)))
            default:
                if let pristine = state.pristine { target = Bitmap(pristine) }
            }
            if let effect, let cg = cgImage(effect.cropped(to: source.extent)) { target = Bitmap(cg) }
            painting = PaintStroke(start: start, target: target, strength: Float(strength), keepEdges: brush == .smooth)
            painting?.dab(p, radius: radius)
            publishStroke()
        }
        if brush == .bloat || brush == .pinch { moveStroke(to: p, radius: radius, strength: strength) }
    }

    func moveStroke(to p: CGPoint, radius: Double, strength: Double) {
        guard let brush = activeBrush else { return }
        let dx = Double(p.x - lastPoint.x), dy = Double(p.y - lastPoint.y)
        let steps = max(1, Int((dx * dx + dy * dy).squareRoot() / max(radius * 0.2, 1)))
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let q = CGPoint(x: lastPoint.x + CGFloat(dx) * t, y: lastPoint.y + CGFloat(dy) * t)
            switch brush {
            case .liquify:
                let d = CGPoint(x: CGFloat(dx) / CGFloat(steps), y: CGFloat(dy) / CGFloat(steps))
                liquify?.add(.push(center: q, delta: CGPoint(x: d.x * CGFloat(strength), y: d.y * CGFloat(strength)), radius: radius))
            case .bloat, .pinch:
                liquify?.add(.zoom(center: q, radius: radius, amount: (brush == .bloat ? 0.08 : -0.08) * strength, horizontalOnly: false))
            default:
                painting?.dab(q, radius: radius)
            }
        }
        lastPoint = p
        publishStroke()
    }

    private func publishStroke() {
        if let result = liquify?.result ?? painting?.result { state.base = result.cgImage() }
    }

    func endStroke() {
        liquify = nil
        painting = nil
        activeBrush = nil
    }

    // MARK: AI 消除

    func erase() {
        guard !maskStrokes.isEmpty, !busy else { return }
        checkpoint()
        bakeFace()
        guard let base = state.base else { return }
        let strokes = maskStrokes
        busy = true
        queue.async {
            do {
                if self.inpainter == nil {
                    guard let url = Bundle.main.url(forResource: "LaMa", withExtension: "mlmodelc") else {
                        throw InpaintError(text: "安装包里缺少 AI 模型")
                    }
                    self.inpainter = try Inpainter(url: url)
                }
                let result = try self.inpainter!.run(Bitmap(base), strokes: strokes).cgImage()
                DispatchQueue.main.async {
                    self.state.base = result
                    self.maskStrokes = []
                    self.busy = false
                }
            } catch {
                DispatchQueue.main.async {
                    self.message = "AI 消除失败：\(error.localizedDescription)"
                    self.busy = false
                }
            }
        }
    }

    // MARK: 渲染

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

    private func color(_ source: CIImage, _ s: EditState) -> CIImage {
        var img = source
        let e = img.extent

        if s.exposure != 0 {
            img = img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: s.exposure])
        }
        if s.brightness != 0 || s.contrast != 1 || s.saturation != 1 {
            img = img.applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: s.brightness, kCIInputContrastKey: s.contrast,
                kCIInputSaturationKey: s.saturation])
        }
        if s.warmth != 0 {
            img = img.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500 + s.warmth * 2500, y: 0),
                "inputTargetNeutral": CIVector(x: 6500, y: 0)])
        }
        if s.highlights != 1 || s.shadows != 0 {
            img = img.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": s.highlights, "inputShadowAmount": s.shadows]).cropped(to: e)
        }
        if s.sharpness != 0 {
            img = img.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: s.sharpness]).cropped(to: e)
        }
        if s.vignette != 0 {
            img = img.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: s.vignette, kCIInputRadiusKey: 2]).cropped(to: e)
        }
        if let name = s.effect {
            let mix = CIFilter.dissolveTransition()
            mix.inputImage = img
            mix.targetImage = apply(name, to: img)
            mix.time = Float(s.intensity)
            img = (mix.outputImage ?? img).cropped(to: e)
        }
        return img
    }

    private func compose(_ s: EditState) -> CGImage? {
        guard let source = retouched(s),
              let cg = cgImage(color(CIImage(cgImage: source), s)) else { return nil }
        if s.text.isEmpty { return cg }
        let size = CGSize(width: cg.width, height: cg.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: cg).draw(at: .zero)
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
        }.cgImage
    }

    // 渲染中又有改动时，结束后再画一次最新状态
    func render() {
        if rendering { dirty = true; return }
        rendering = true
        let s = state
        queue.async {
            let result = self.compose(s)
            DispatchQueue.main.async {
                self.output = result
                self.rendering = false
                if self.dirty { self.dirty = false; self.render() }
            }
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
        let s = state
        busy = true
        queue.async {
            guard let image = self.compose(s) else {
                DispatchQueue.main.async { self.message = "导出失败"; self.busy = false }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: UIImage(cgImage: image))
            }) { ok, _ in
                DispatchQueue.main.async {
                    self.busy = false
                    self.message = ok ? "已保存到相册" : "保存失败，请在设置里允许访问相册"
                }
            }
        }
    }
}
