import SwiftUI
import PhotosUI

enum Tab: String, CaseIterable {
    case erase = "AI消除", face = "面部", brush = "修饰", adjust = "调节"
    case effects = "效果", crop = "裁剪", text = "文字"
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
    Parameter(name: "色温", key: \.warmth, range: -1...1),
    Parameter(name: "高光", key: \.highlights, range: 0.3...1),
    Parameter(name: "阴影", key: \.shadows, range: -1...1),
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
    @StateObject private var editor = Editor()
    @State private var item: PhotosPickerItem?
    @State private var tab = Tab.erase
    @State private var brush = Brush.liquify
    @State private var brushSize = 28.0          // 屏幕上的半径，放大图片后就更精细
    @State private var strength = 0.6
    @State private var color = Color.red
    @State private var selected = 0
    @State private var swipeStart = 0.0
    @State private var erasing = false
    @State private var search = ""

    var body: some View {
        VStack(spacing: 10) {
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
                panel.frame(height: 170).padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 24) {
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
                    await MainActor.run { editor.load(data) }
                }
            }
        }
        .alert(editor.message ?? "", isPresented: Binding(
            get: { editor.message != nil },
            set: { if !$0 { editor.message = nil } })) { Button("好") {} }
    }

    private var mode: CanvasMode {
        switch tab {
        case .erase, .brush: return .brush
        case .adjust, .face: return .swipe
        default: return .view
        }
    }

    @ViewBuilder private var canvas: some View {
        if let image = editor.comparing ? editor.state.pristine : editor.output {
            Canvas(image: image, mode: mode, masks: editor.maskStrokes,
                   began: began, moved: moved, ended: ended)
        } else {
            Text("点左上角“打开”选择照片")
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func began(_ p: CGPoint, _ zoom: Double) {
        let radius = brushSize / zoom
        if tab == .erase {
            erasing = true
            editor.maskStrokes.append(MaskStroke(points: [p], radius: radius))
        } else if tab == .brush {
            editor.beginStroke(brush, at: p, radius: radius, strength: strength, color: color)
        } else {
            editor.checkpoint()
            swipeStart = editor.state[keyPath: parameters[selected].key]
        }
    }

    private func moved(_ p: CGPoint, _ zoom: Double, _ distance: CGFloat) {
        if tab == .erase {
            if erasing, !editor.maskStrokes.isEmpty {
                editor.maskStrokes[editor.maskStrokes.count - 1].points.append(p)
            }
        } else if tab == .brush {
            editor.moveStroke(to: p, radius: brushSize / zoom, strength: strength)
        } else {
            // 左右滑动微调：滑满约 400 点走完整个范围
            let item = parameters[selected]
            let span = item.range.upperBound - item.range.lowerBound
            let value = swipeStart + Double(distance) / 400 * span
            editor.state[keyPath: item.key] = min(max(value, item.range.lowerBound), item.range.upperBound)
        }
    }

    private func ended() {
        erasing = false
        editor.endStroke()
    }

    private var parameters: [Parameter] { tab == .face ? faceAdjustments : adjustments }

    @ViewBuilder private var panel: some View {
        switch tab {
        case .erase:
            VStack(spacing: 12) {
                Text("用手指涂住要消除的东西，双指可放大").font(.caption).foregroundColor(.secondary)
                HStack { Text("笔刷"); Slider(value: $brushSize, in: 6...70) }
                HStack(spacing: 30) {
                    Button("清除涂抹") { editor.maskStrokes = [] }
                    Button("开始 AI 消除") { editor.erase() }.buttonStyle(.borderedProminent)
                }.disabled(editor.maskStrokes.isEmpty)
            }
        case .brush:
            VStack(spacing: 12) {
                chips(Brush.allCases.map { $0.rawValue }, current: Brush.allCases.firstIndex(of: brush)!) {
                    brush = Brush.allCases[$0]
                }
                HStack { Text("笔刷"); Slider(value: $brushSize, in: 6...90) }
                HStack { Text("力度"); Slider(value: $strength, in: 0.1...1) }
                if brush == .paint { ColorPicker("画笔颜色", selection: $color) }
            }
        case .adjust: parameterPanel
        case .face:
            VStack {
                parameterPanel
                if editor.faceCount == 0 {
                    Text("没有识别到人脸，可以用“修饰”里的液化手动调整").font(.caption).foregroundColor(.orange)
                }
            }
        case .effects: effectsPanel
        case .crop:
            VStack(spacing: 18) {
                HStack(spacing: 30) {
                    Button("旋转90°") { editor.transform(rotate: true) }
                    Button("镜像") { editor.transform(mirror: true) }
                }
                chips(["1:1", "4:3", "3:4", "16:9", "9:16"], current: -1) {
                    editor.transform(aspect: [1, 4.0 / 3, 0.75, 16.0 / 9, 9.0 / 16][$0])
                }
                Text("居中裁剪，裁错了点“撤销”").font(.caption).foregroundColor(.secondary)
            }
        case .text:
            VStack {
                TextField("输入文字", text: $editor.state.text).textFieldStyle(.roundedBorder)
                ColorPicker("文字颜色", selection: $editor.state.textColor)
                slider("大小", \.textSize, 0.03...0.2)
                slider("位置", \.textY, 0...0.95)
            }
        }
    }

    private var parameterPanel: some View {
        VStack(spacing: 12) {
            chips(parameters.map { $0.name }, current: selected) { selected = $0 }
            let item = parameters[min(selected, parameters.count - 1)]
            slider(item.name, item.key, item.range)
            Text("也可以直接在图片上左右滑动微调").font(.caption).foregroundColor(.secondary)
        }
    }

    private func chips(_ names: [String], current: Int, pick: @escaping (Int) -> Void) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(names.indices, id: \.self) { i in
                    Button(names[i]) { pick(i) }
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(current == i ? Color.yellow.opacity(0.3) : Color.white.opacity(0.1))
                        .cornerRadius(8)
                        .foregroundColor(.white)
                }
            }
        }
    }

    private var effectsPanel: some View {
        VStack {
            TextField("搜索效果（共\(Editor.effects.count)个）", text: $search).textFieldStyle(.roundedBorder)
            ScrollView(.horizontal) {
                LazyHStack {
                    Button("无效果") { editor.checkpoint(); editor.state.effect = nil }
                    ForEach(Editor.effects.filter {
                        search.isEmpty || Editor.title($0).localizedCaseInsensitiveContains(search) || $0.localizedCaseInsensitiveContains(search)
                    }, id: \.self) { name in
                        Button {
                            editor.checkpoint(); editor.state.effect = name
                        } label: {
                            VStack {
                                if let t = editor.thumbnail(name) {
                                    Image(uiImage: t).resizable().scaledToFill()
                                        .frame(width: 64, height: 64).clipped().cornerRadius(8)
                                }
                                Text(Editor.title(name)).font(.caption2).lineLimit(1).frame(width: 70)
                            }
                            .foregroundColor(editor.state.effect == name ? .yellow : .white)
                        }
                    }
                }
            }
            slider("强度", \.intensity, 0...1)
        }
    }

    private func slider(_ label: String, _ key: WritableKeyPath<EditState, Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(label).frame(width: 56, alignment: .leading)
            Slider(value: Binding(get: { editor.state[keyPath: key] },
                                  set: { editor.state[keyPath: key] = $0 }),
                   in: range) { began in if began { editor.checkpoint() } }
        }
    }
}
