import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import Photos

struct EditState: Equatable {
    var base: CGImage?         // 背景图层（已写入像素的修改）
    var pristine: CGImage?     // 只做过裁剪旋转的原图，给“还原笔”和“对比”用
    var layers: [Layer] = []
    var selection: Mask?
    var exposure = 0.0, brightness = 0.0, contrast = 1.0, saturation = 1.0
    var warmth = 0.0, highlights = 1.0, shadows = 0.0, sharpness = 0.0, vignette = 0.0
    var hue = 0.0, vibrance = 0.0, tint = 0.0, clarity = 0.0
    var curveBlack = 0.0, curveDark = 0.0, curveMid = 0.0, curveLight = 0.0, curveWhite = 0.0
    var face = FaceParams()
    var effect: String? = nil
    var intensity = 1.0

    static func == (a: EditState, b: EditState) -> Bool {
        a.base === b.base && a.pristine === b.pristine && a.layers == b.layers && a.selection === b.selection
            && a.numbers == b.numbers && a.face == b.face && a.effect == b.effect
    }

    private var numbers: [Double] {
        [exposure, brightness, contrast, saturation, warmth, highlights, shadows, sharpness, vignette,
         hue, vibrance, tint, clarity, curveBlack, curveDark, curveMid, curveLight, curveWhite, intensity]
    }

    // 调色和滤镜归零（它们已经写进像素时用）
    mutating func clearColor() {
        var clean = EditState()
        clean.base = base; clean.pristine = pristine; clean.layers = layers
        clean.selection = selection; clean.face = face
        self = clean
    }
}

enum Brush: String, CaseIterable {
    case liquify = "液化", bloat = "膨胀", pinch = "收缩", clone = "仿制图章", smooth = "磨皮", white = "美白"
    case lighten = "提亮", darken = "加深", blur = "模糊", sharpen = "锐化"
    case mosaic = "马赛克", paint = "画笔", restore = "还原笔"
}

enum SelectTool: String, CaseIterable {
    case rect = "矩形", ellipse = "椭圆", lasso = "套索", wand = "魔棒", paint = "涂选"
}

final class Editor: ObservableObject {
    @Published var state = EditState() {
        didSet {
            if state.selection !== oldValue.selection { overlay = state.selection?.overlay() }
            if state != oldValue { render() }
        }
    }
    @Published var output: CGImage?
    @Published var overlay: CGImage?
    @Published var message: String?
    @Published var busy = false
    @Published var comparing = false
    @Published var maskStrokes: [MaskStroke] = []
    @Published var preview: [CGPoint] = []          // 正在画的选区轮廓
    @Published var faceCount: Int?
    @Published var selected: UUID?                  // 当前图层
    @Published var cloneSource: CGPoint?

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
    private var erasing: (id: UUID, scale: CGFloat)?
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
        guard let cg = decode(data, side: 2560), let img = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            message = "无法读取这张图片"; return
        }
        original = cg
        thumb = Self.limit(img, 160)
        thumbs = [:]
        history = []
        maskStrokes = []
        faceCount = nil
        selected = nil
        cloneSource = nil
        var s = EditState()
        s.base = cg
        s.pristine = cg
        state = s
    }

    func decode(_ data: Data, side: CGFloat) -> CGImage? {
        guard let img = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        return cgImage(Self.limit(img, side))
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
        selected = nil
        var s = EditState()
        s.base = original
        s.pristine = original
        state = s
    }

    // 模板等生成的新画布
    func replace(base: CGImage, layers: [Layer]) {
        checkpoint()
        maskStrokes = []
        var s = EditState()
        s.base = base
        s.pristine = base
        s.layers = layers
        selected = layers.last?.id
        state = s
    }

    // MARK: 裁剪旋转

    func transform(aspect: Double? = nil, crop: CGRect? = nil, rotate: Bool = false, mirror: Bool = false) {
        guard let base = state.base else { return }
        checkpoint()
        bakeFace()
        maskStrokes = []
        let w = CGFloat(base.width), h = CGFloat(base.height)
        var area = crop
        if let aspect {
            var cw = w, ch = w / aspect
            if ch > h { ch = h; cw = ch * aspect }
            area = CGRect(x: floor((w - cw) / 2), y: floor((h - ch) / 2), width: floor(cw), height: floor(ch))
        }
        func change(_ image: CGImage) -> CGImage {
            if let area { return image.cropping(to: area) ?? image }
            var img = CIImage(cgImage: image)
            if mirror { img = Self.normalize(img.oriented(.upMirrored)) }
            if rotate { img = Self.normalize(img.oriented(.right)) }
            return cgImage(img) ?? image
        }
        var s = state
        s.base = change(s.base!)
        s.pristine = change(s.pristine!)
        s.selection = nil
        for i in s.layers.indices {
            var c = s.layers[i].center
            if let area { c = CGPoint(x: c.x - area.minX, y: c.y - area.minY) }
            if mirror { c.x = w - c.x; s.layers[i].rotation *= -1 }
            if rotate { c = CGPoint(x: h - c.y, y: c.x); s.layers[i].rotation += .pi / 2 }
            s.layers[i].center = c
        }
        state = s
    }

    func cropToSelection() {
        if let box = state.selection?.bounds() { transform(crop: box) }
    }

    // MARK: 图层

    var layer: Layer? { state.layers.first { $0.id == selected } }

    func update(_ change: (inout Layer) -> Void) {
        guard let i = state.layers.firstIndex(where: { $0.id == selected }) else { return }
        change(&state.layers[i])
    }

    func add(_ layer: Layer) {
        checkpoint()
        state.layers.append(layer)
        selected = layer.id
    }

    var middle: CGPoint {
        CGPoint(x: CGFloat(state.base?.width ?? 0) / 2, y: CGFloat(state.base?.height ?? 0) / 2)
    }

    private var width: CGFloat { CGFloat(state.base?.width ?? 1000) }

    func addPhotoLayer(_ data: Data) {
        guard state.base != nil, let cg = decode(data, side: 1600) else { message = "无法读取这张图片"; return }
        add(Layer(name: "图片", image: cg, center: middle, scale: width * 0.6 / CGFloat(cg.width)))
    }

    func addText(_ text: String, color: Color) {
        guard state.base != nil, !text.isEmpty else { return }
        let c = Art.components(color)
        add(Layer(name: "文字", image: Art.text(text, color: c, size: width / 10), center: middle, text: text, textColor: c))
    }

    func editText(_ text: String? = nil, color: Color? = nil) {
        guard let current = layer, current.text != nil else { return }
        let t = text ?? current.text!
        let c = color.map { Art.components($0) } ?? current.textColor
        if t.isEmpty { return }
        update {
            $0.text = t
            $0.textColor = c
            $0.image = Art.text(t, color: c, size: width / 10)
        }
    }

    func addSticker(_ emoji: String) {
        guard state.base != nil else { return }
        add(Layer(name: "贴纸 \(emoji)", image: Art.text(emoji, color: [1, 1, 1], size: width / 5), center: middle))
    }

    func addColorLayer(_ color: Color) {
        guard let base = state.base else { return }
        let image = Art.solid(UIColor(color), width: base.width, height: base.height)
        add(Layer(name: "颜色", image: image, center: middle, opacity: 0.5, blend: .soft))
    }

    func duplicate() {
        guard var copy = layer else { return }
        copy.id = UUID()
        copy.center.x += width * 0.05
        add(copy)
    }

    func deleteLayer() {
        checkpoint()
        state.layers.removeAll { $0.id == selected }
        selected = state.layers.last?.id
    }

    func move(by offset: Int) {
        guard let i = state.layers.firstIndex(where: { $0.id == selected }),
              state.layers.indices.contains(i + offset) else { return }
        checkpoint()
        state.layers.swapAt(i, i + offset)
    }

    func mergeAll() {
        guard state.base != nil, !state.layers.isEmpty else { return }
        checkpoint()
        busy = true
        let s = state
        queue.async {
            let image = self.compose(s)
            DispatchQueue.main.async {
                if let image {
                    var clean = EditState()
                    clean.base = image
                    clean.pristine = image
                    self.selected = nil
                    self.state = clean
                }
                self.busy = false
            }
        }
    }

    // 图层橡皮擦
    func beginLayerErase(at p: CGPoint, radius: Double) {
        guard let current = layer else { return }
        checkpoint()
        let start = Bitmap(current.image)
        painting = PaintStroke(start: start, target: Bitmap(width: start.width, height: start.height),
                               strength: 1, keepEdges: false)
        erasing = (current.id, current.scale)
        lastPoint = current.local(p)
        moveLayerErase(to: p, radius: radius)
    }

    func moveLayerErase(to p: CGPoint, radius: Double) {
        guard let erasing, let current = layer, current.id == erasing.id else { return }
        let q = current.local(p)
        dabLine(to: q, radius: radius / Double(erasing.scale))
        if let result = painting?.result { update { $0.image = result.cgImage() } }
    }

    private func dabLine(to q: CGPoint, radius: Double) {
        let dx = q.x - lastPoint.x, dy = q.y - lastPoint.y
        let steps = max(1, Int(Double(hypot(dx, dy)) / max(radius * 0.2, 1)))
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            painting?.dab(CGPoint(x: lastPoint.x + dx * t, y: lastPoint.y + dy * t), radius: radius)
        }
        lastPoint = q
    }

    // MARK: 选区

    private func setSelection(_ mask: Mask, _ mode: Combine) {
        checkpoint()
        state.selection = state.selection.map { $0.combined(with: mask, mode) } ?? (mode == .subtract ? nil : mask)
    }

    func finishSelection(_ tool: SelectTool, points: [CGPoint], radius: Double, tolerance: Double, mode: Combine) {
        defer { preview = [] }
        guard let base = state.base, let first = points.first, let last = points.last else { return }
        let w = base.width, h = base.height
        let box = CGRect(x: min(first.x, last.x), y: min(first.y, last.y),
                         width: abs(last.x - first.x), height: abs(last.y - first.y))
        let path = CGMutablePath()
        switch tool {
        case .wand:
            setSelection(Mask.wand(Bitmap(base), at: first, tolerance: Int(tolerance)), mode)
            return
        case .rect:
            if box.width < 2 { return }
            path.addRect(box)
        case .ellipse:
            if box.width < 2 { return }
            path.addEllipse(in: box)
        case .lasso:
            if points.count < 3 { return }
            path.addLines(between: points)
            path.closeSubpath()
        case .paint:
            path.move(to: first)
            points.forEach { path.addLine(to: $0) }
            setSelection(Mask.path(path, width: w, height: h, lineWidth: CGFloat(radius * 2)), mode)
            return
        }
        setSelection(Mask.path(path, width: w, height: h), mode)
    }

    func selectSubject() {
        guard let base = state.base, !busy else { return }
        busy = true
        queue.async {
            let mask = Mask.subject(base)
            DispatchQueue.main.async {
                self.busy = false
                if let mask { self.setSelection(mask, .replace) }
                else { self.message = "没有识别出主体，可以用套索或魔棒手动选" }
            }
        }
    }

    func selectAll() {
        guard let base = state.base else { return }
        setSelection(Mask(width: base.width, height: base.height,
                          data: [UInt8](repeating: 255, count: base.width * base.height)), .replace)
    }

    func invertSelection() {
        guard let s = state.selection else { return }
        checkpoint()
        state.selection = s.inverted()
    }

    func feather() {
        guard let s = state.selection else { return }
        checkpoint()
        state.selection = s.feathered(max(2, s.width / 200))
    }

    func deselect() {
        checkpoint()
        state.selection = nil
    }

    // 对背景做一次只影响选区的修改
    private func paintSelection(_ make: @escaping (CGImage, Mask) -> Bitmap?) {
        guard !busy, state.selection != nil else { return }
        checkpoint()
        bakeFace()
        guard let base = state.base, let mask = state.selection else { return }
        busy = true
        queue.async {
            let result = make(base, mask)?.cgImage()
            DispatchQueue.main.async {
                if let result { self.state.base = result }
                self.busy = false
            }
        }
    }

    func copyToLayer() {
        guard let base = state.base, let mask = state.selection, let box = mask.bounds() else { return }
        bakeFace()
        guard let image = mask.cut(Bitmap(state.base ?? base)).cgImage().cropping(to: box) else { return }
        add(Layer(name: "抠图", image: image, center: CGPoint(x: box.midX, y: box.midY)))
    }

    func deleteSelection() {
        paintSelection { base, mask in
            mask.blend(Bitmap(base), Bitmap(width: base.width, height: base.height))
        }
    }

    func fillSelection(_ color: Color) {
        let ui = UIColor(color)
        paintSelection { base, mask in
            mask.blend(Bitmap(base), Bitmap(Art.solid(ui, width: base.width, height: base.height)))
        }
    }

    // 虚化选区以外的部分
    func blurOutside() {
        paintSelection { base, mask in
            let source = CIImage(cgImage: base)
            let blurred = source.clampedToExtent()
                .applyingGaussianBlur(sigma: Double(max(base.width, base.height)) / 90).cropped(to: source.extent)
            return self.cgImage(blurred).map { mask.inverted().blend(Bitmap(base), Bitmap($0)) }
        }
    }

    // 把当前的调节和效果只用在选区上
    func applyColorToSelection() {
        guard state.selection != nil, !busy else { return }
        let s = state
        paintSelection { base, mask in
            self.cgImage(self.color(CIImage(cgImage: base), s)).map { mask.blend(Bitmap(base), Bitmap($0)) }
        }
        state.clearColor()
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
        if brush == .clone && cloneSource == nil { cloneSource = p; return }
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
            case .blur:
                effect = source.clampedToExtent().applyingGaussianBlur(sigma: side / 120)
            case .sharpen:
                effect = source.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 1.5])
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
            case .clone:
                if let from = cloneSource { target = start.shifted(Int(from.x - p.x), Int(from.y - p.y)) }
            default:
                if let pristine = state.pristine { target = Bitmap(pristine) }
            }
            if let effect, let cg = cgImage(effect.cropped(to: source.extent)) { target = Bitmap(cg) }
            painting = PaintStroke(start: start, target: target, strength: Float(strength), keepEdges: brush == .smooth)
            painting?.limit = state.selection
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
        erasing = nil
    }

    // MARK: AI 消除

    func erase(useSelection: Bool = false) {
        guard !busy, useSelection ? state.selection != nil : !maskStrokes.isEmpty else { return }
        checkpoint()
        bakeFace()
        guard let base = state.base else { return }
        let strokes = maskStrokes
        let selection = useSelection ? state.selection : nil
        busy = true
        queue.async {
            do {
                if self.inpainter == nil {
                    guard let url = Bundle.main.url(forResource: "LaMa", withExtension: "mlmodelc") else {
                        throw InpaintError(text: "安装包里缺少 AI 模型")
                    }
                    self.inpainter = try Inpainter(url: url)
                }
                let image = Bitmap(base)
                let result = try selection.map { try self.inpainter!.run(image, selection: $0) }
                    ?? self.inpainter!.run(image, strokes: strokes)
                let cg = result.cgImage()
                DispatchQueue.main.async {
                    self.state.base = cg
                    self.state.selection = nil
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

    func color(_ source: CIImage, _ s: EditState) -> CIImage {
        var img = source
        let e = img.extent
        func filter(_ name: String, _ values: [String: Any]) {
            img = img.applyingFilter(name, parameters: values).cropped(to: e)
        }

        if s.exposure != 0 { filter("CIExposureAdjust", [kCIInputEVKey: s.exposure]) }
        if s.brightness != 0 || s.contrast != 1 || s.saturation != 1 {
            filter("CIColorControls", [kCIInputBrightnessKey: s.brightness, kCIInputContrastKey: s.contrast,
                                       kCIInputSaturationKey: s.saturation])
        }
        if s.vibrance != 0 { filter("CIVibrance", ["inputAmount": s.vibrance]) }
        if s.hue != 0 { filter("CIHueAdjust", [kCIInputAngleKey: s.hue * Double.pi]) }
        if s.warmth != 0 || s.tint != 0 {
            filter("CITemperatureAndTint", ["inputNeutral": CIVector(x: 6500 + s.warmth * 2500, y: s.tint * 100),
                                            "inputTargetNeutral": CIVector(x: 6500, y: 0)])
        }
        if s.highlights != 1 || s.shadows != 0 {
            filter("CIHighlightShadowAdjust", ["inputHighlightAmount": s.highlights, "inputShadowAmount": s.shadows])
        }
        if [s.curveBlack, s.curveDark, s.curveMid, s.curveLight, s.curveWhite].contains(where: { $0 != 0 }) {
            filter("CIToneCurve", ["inputPoint0": CIVector(x: 0, y: s.curveBlack),
                                   "inputPoint1": CIVector(x: 0.25, y: 0.25 + s.curveDark),
                                   "inputPoint2": CIVector(x: 0.5, y: 0.5 + s.curveMid),
                                   "inputPoint3": CIVector(x: 0.75, y: 0.75 + s.curveLight),
                                   "inputPoint4": CIVector(x: 1, y: 1 + s.curveWhite)])
        }
        if s.clarity != 0 {
            img = img.clampedToExtent()
                .applyingFilter("CIUnsharpMask", parameters: [
                    kCIInputRadiusKey: Double(max(e.width, e.height)) / 100, kCIInputIntensityKey: s.clarity])
                .cropped(to: e)
        }
        if s.sharpness != 0 { filter("CISharpenLuminance", [kCIInputSharpnessKey: s.sharpness]) }
        if s.vignette != 0 { filter("CIVignette", [kCIInputIntensityKey: s.vignette, kCIInputRadiusKey: 2]) }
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
        return Layer.flatten(cg, s.layers)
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

    // 取当前成品（模板用）
    func snapshot(_ done: @escaping (CGImage) -> Void) {
        let s = state
        busy = true
        queue.async {
            let image = self.compose(s)
            DispatchQueue.main.async {
                self.busy = false
                if let image { done(image) }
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

    // 存成 PNG，保留透明背景
    func save() {
        let s = state
        busy = true
        queue.async {
            guard let image = self.compose(s), let data = UIImage(cgImage: image).pngData() else {
                DispatchQueue.main.async { self.message = "导出失败"; self.busy = false }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }) { ok, _ in
                DispatchQueue.main.async {
                    self.busy = false
                    self.message = ok ? "已保存到相册" : "保存失败，请在设置里允许访问相册"
                }
            }
        }
    }
}
