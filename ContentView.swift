import SwiftUI
import PhotosUI

enum Tab: String, CaseIterable {
    case layers = "图层", select = "选区", template = "模板", erase = "AI消除", face = "面部"
    case brush = "修饰", adjust = "调节", effects = "效果", crop = "裁剪", add = "文字贴纸"
}

struct Parameter {
    let name: String
    let key: WritableKeyPath<EditState, Double>
    let range: ClosedRange<Double>
}

let adjustments = [
    Parameter(name: "曝光", key: \.exposure, range: -2...2),
    Parameter(name: "亮度", key: \.brightness, range: -0.5...0.5),
    Parameter(name: "对比度", key: \.contrast, range: 0.5...1.8),
    Parameter(name: "饱和度", key: \.saturation, range: 0...2),
    Parameter(name: "自然饱和", key: \.vibrance, range: -1...1),
    Parameter(name: "色相", key: \.hue, range: -1...1),
    Parameter(name: "色温", key: \.warmth, range: -1...1),
    Parameter(name: "色调", key: \.tint, range: -1...1),
    Parameter(name: "高光", key: \.highlights, range: 0.3...1),
    Parameter(name: "阴影", key: \.shadows, range: -1...1),
    Parameter(name: "曲线黑场", key: \.curveBlack, range: -0.2...0.3),
    Parameter(name: "曲线暗部", key: \.curveDark, range: -0.2...0.2),
    Parameter(name: "曲线中间", key: \.curveMid, range: -0.25...0.25),
    Parameter(name: "曲线亮部", key: \.curveLight, range: -0.2...0.2),
    Parameter(name: "曲线白场", key: \.curveWhite, range: -0.3...0.2),
    Parameter(name: "清晰度", key: \.clarity, range: 0...1.5),
    Parameter(name: "锐化", key: \.sharpness, range: 0...2),
    Parameter(name: "暗角", key: \.vignette, range: 0...2)
]

let faceAdjustments = [
    Parameter(name: "瘦脸", key: \.face.slim, range: -1...1),
    Parameter(name: "大眼", key: \.face.eyes, range: -1...1),
    Parameter(name: "瘦鼻", key: \.face.nose, range: -1...1),
    Parameter(name: "嘴型", key: \.face.mouth, range: -1...1),
    Parameter(name: "磨皮", key: \.face.smooth, range: 0...1),
    Parameter(name: "美白", key: \.face.white, range: 0...1)
]

struct ContentView: View {
    @StateObject var editor = Editor()
    @State private var item: PhotosPickerItem?
    @State var layerItem: PhotosPickerItem?
    @State var collageItems: [PhotosPickerItem] = []
    @State var tab = Tab.layers
    @State var brush = Brush.liquify
    @State var brushSize = 28.0          // 屏幕上的半径，放大图片后就更精细
    @State var strength = 0.6
    @State var color = Color.red
    @State var selected = 0
    @State var tool = SelectTool.lasso
    @State var combine = Combine.replace
    @State var tolerance = 32.0
    @State var layerEraser = false
    @State var newText = ""
    @State var search = ""
    @State private var swipeStart = 0.0
    @State private var stroking = false
    @State private var points: [CGPoint] = []
    @State private var radius = 0.0
    @State private var dragStart = CGPoint.zero
    @State private var layerStart = CGPoint.zero

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                PhotosPicker("打开", selection: $item, matching: .images)
                Spacer()
                Text("Jack Pohto").font(.headline)
                Spacer()
                Button("保存") { editor.save() }.disabled(editor.output == nil || editor.busy)
            }.padding(.horizontal)
            canvas
            if editor.output != nil {
                HStack {
                    Button("撤销") { editor.undo() }
                    Spacer()
                    Text("按住对比")
                        .foregroundColor(.accentColor)
                        .onLongPressGesture(minimumDuration: 60, maximumDistance: 40,
                                            perform: {}, onPressingChanged: { editor.comparing = $0 })
                    Spacer()
                    Button("全部还原") { editor.reset() }
                }.padding(.horizontal)
                panel.frame(height: 200).padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 22) {
                        ForEach(Tab.allCases, id: \.self) { t in
                            Button(t.rawValue) {
                                tab = t
                                selected = 0
                                editor.maskStrokes = []
                                if t == .face { editor.detectFaces() }
                            }.foregroundColor(tab == t ? .yellow : .white)
                        }
                    }.padding(.horizontal)
                }
            }
        }
        .padding(.vertical, 8)
        .disabled(editor.busy)
        .overlay {
            if editor.busy { ProgressView("处理中…").padding(24).background(.thinMaterial).cornerRadius(12) }
        }
        .onChange(of: item) { new in
            Task {
                if let data = try? await new?.loadTransferable(type: Data.self) {
                    await MainActor.run { editor.load(data); item = nil }
                }
            }
        }
        .onChange(of: layerItem) { new in
            Task {
                if let data = try? await new?.loadTransferable(type: Data.self) {
                    await MainActor.run { editor.addPhotoLayer(data); layerItem = nil }
                }
            }
        }
        .onChange(of: collageItems) { new in
            if new.count < 2 { return }
            Task {
                var files: [Data] = []
                for i in new {
                    if let data = try? await i.loadTransferable(type: Data.self) { files.append(data) }
                }
                let loaded = files
                await MainActor.run {
                    let photos = loaded.compactMap { editor.decode($0, side: 1200) }
                    if photos.count >= 2 {
                        if editor.state.base == nil { editor.load(loaded[0]) }
                        editor.replace(base: Template.collage(photos), layers: [])
                    }
                    collageItems = []
                }
            }
        }
        .alert(editor.message ?? "", isPresented: Binding(
            get: { editor.message != nil },
            set: { if !$0 { editor.message = nil } })) { Button("好") {} }
    }

    private var mode: CanvasMode {
        switch tab {
        case .erase, .brush, .select: return .brush
        case .adjust, .face: return .swipe
        case .layers, .add:
            if editor.layer == nil { return .view }
            return layerEraser && tab == .layers ? .brush : .layer
        default: return .view
        }
    }

    @ViewBuilder private var canvas: some View {
        if let image = editor.comparing ? editor.state.pristine : editor.output {
            Canvas(image: image, mode: mode, masks: editor.maskStrokes,
                   overlay: editor.overlay,
                   outline: (tab == .layers || tab == .add) ? (editor.layer?.corners ?? []) : [],
                   preview: editor.preview,
                   began: began, moved: moved, ended: ended, pinched: pinched)
        } else {
            VStack(spacing: 20) {
                Text("点左上角“打开”选择照片").foregroundColor(.secondary)
                PhotosPicker("或者多选照片做拼图", selection: $collageItems, maxSelectionCount: 9, matching: .images)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: 手势

    private func began(_ p: CGPoint, _ zoom: Double) {
        if zoom < 0 { editor.checkpoint(); return }     // 双指缩放旋转图层
        radius = brushSize / zoom
        switch tab {
        case .erase:
            stroking = true
            editor.maskStrokes.append(MaskStroke(points: [p], radius: radius))
        case .brush:
            editor.beginStroke(brush, at: p, radius: radius, strength: strength, color: color)
        case .select:
            stroking = true
            points = [p]
        case .layers, .add:
            if layerEraser && tab == .layers {
                editor.beginLayerErase(at: p, radius: radius)
            } else {
                editor.checkpoint()
                dragStart = p
                layerStart = editor.layer?.center ?? .zero
            }
        default:
            editor.checkpoint()
            swipeStart = editor.state[keyPath: parameters[selected].key]
        }
    }

    private func moved(_ p: CGPoint, _ zoom: Double, _ distance: CGFloat) {
        switch tab {
        case .erase:
            if stroking, !editor.maskStrokes.isEmpty {
                editor.maskStrokes[editor.maskStrokes.count - 1].points.append(p)
            }
        case .brush:
            editor.moveStroke(to: p, radius: brushSize / zoom, strength: strength)
        case .select:
            points.append(p)
            editor.preview = shape(points)
        case .layers, .add:
            if layerEraser && tab == .layers {
                editor.moveLayerErase(to: p, radius: brushSize / zoom)
            } else {
                editor.update { $0.center = CGPoint(x: layerStart.x + p.x - dragStart.x, y: layerStart.y + p.y - dragStart.y) }
            }
        default:
            // 左右滑动微调：滑满约 400 点走完整个范围
            let item = parameters[selected]
            let span = item.range.upperBound - item.range.lowerBound
            let value = swipeStart + Double(distance) / 400 * span
            editor.state[keyPath: item.key] = min(max(value, item.range.lowerBound), item.range.upperBound)
        }
    }

    private func ended() {
        if tab == .select && stroking {
            editor.finishSelection(tool, points: points, radius: radius, tolerance: tolerance, mode: combine)
        }
        stroking = false
        points = []
        editor.endStroke()
    }

    private func pinched(_ scale: CGFloat, _ angle: CGFloat) {
        editor.update {
            $0.scale = min(max($0.scale * scale, 0.05), 20)
            $0.rotation += angle
        }
    }

    // 选区画到一半时的虚线轮廓
    private func shape(_ points: [CGPoint]) -> [CGPoint] {
        guard let a = points.first, let b = points.last else { return [] }
        switch tool {
        case .rect:
            return [a, CGPoint(x: b.x, y: a.y), b, CGPoint(x: a.x, y: b.y)]
        case .ellipse:
            let box = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
            return (0..<48).map {
                let t = CGFloat($0) / 48 * 2 * .pi
                return CGPoint(x: box.midX + cos(t) * box.width / 2, y: box.midY + sin(t) * box.height / 2)
            }
        case .wand: return []
        default: return points
        }
    }

    var parameters: [Parameter] { tab == .face ? faceAdjustments : adjustments }
}
