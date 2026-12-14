import SwiftUI
import PhotosUI

enum Tab: String, CaseIterable {
    case effects = "效果", adjust = "调节", crop = "裁剪", brush = "画笔", text = "文字"
}

struct ContentView: View {
    @StateObject private var editor = Editor()
    @State private var item: PhotosPickerItem?
    @State private var tab = Tab.effects
    @State private var brushColor = Color.red
    @State private var brushWidth = 0.03
    @State private var mosaic = false
    @State private var drawing = false
    @State private var search = ""

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                PhotosPicker("打开", selection: $item, matching: .images)
                Spacer()
                Text("Jack Pohto").font(.headline)
                Spacer()
                Button("保存") { editor.save() }.disabled(editor.output == nil)
            }
            canvas
            if editor.output != nil {
                HStack {
                    Button("撤销") { editor.undo() }
                    Spacer()
                    Button("还原") { editor.reset() }
                }
                panel.frame(height: 190)
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented)
            }
        }
        .padding()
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

    private var canvas: some View {
        GeometryReader { geo in
            if let img = editor.output {
                let k = min(geo.size.width / img.size.width, geo.size.height / img.size.height)
                let w = img.size.width * k, h = img.size.height * k
                Image(uiImage: img).resizable()
                    .frame(width: w, height: h)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            guard tab == .brush else { return }
                            let p = CGPoint(x: v.location.x / w, y: v.location.y / h)
                            if !drawing {
                                drawing = true
                                editor.checkpoint()
                                editor.state.strokes.append(
                                    Stroke(points: [p], color: brushColor, width: brushWidth, mosaic: mosaic))
                            } else if !editor.state.strokes.isEmpty {
                                editor.state.strokes[editor.state.strokes.count - 1].points.append(p)
                            }
                        }
                        .onEnded { _ in drawing = false })
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            } else {
                Text("点左上角“打开”选择照片")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder private var panel: some View {
        switch tab {
        case .effects: effectsPanel
        case .adjust:
            ScrollView {
                slider("曝光", \.exposure, -2...2)
                slider("亮度", \.brightness, -0.5...0.5)
                slider("对比度", \.contrast, 0.5...1.8)
                slider("饱和度", \.saturation, 0...2)
                slider("色温", \.warmth, -1...1)
                slider("高光", \.highlights, 0.3...1)
                slider("阴影", \.shadows, -1...1)
                slider("锐化", \.sharpness, 0...2)
                slider("暗角", \.vignette, 0...2)
            }
        case .crop:
            VStack(spacing: 16) {
                HStack(spacing: 24) {
                    Button("旋转90°") { geometry { $0.turns += 1 } }
                    Button("镜像") {
                        geometry {
                            // 旋转了奇数次时，先补偿方向，保证是左右翻转
                            if $0.turns % 2 == 1 { $0.turns += 2 }
                            $0.mirrored.toggle()
                        }
                    }
                }
                HStack(spacing: 16) {
                    ForEach([("原图", 0.0), ("1:1", 1.0), ("4:3", 4.0 / 3), ("3:4", 0.75), ("16:9", 16.0 / 9), ("9:16", 9.0 / 16)], id: \.0) { r in
                        Button(r.0) { geometry { $0.aspect = r.1 } }
                    }
                }
                Text("裁剪或旋转会清除画笔痕迹").font(.caption).foregroundColor(.secondary)
            }
        case .brush:
            VStack {
                Toggle("马赛克", isOn: $mosaic)
                ColorPicker("画笔颜色", selection: $brushColor)
                HStack { Text("粗细"); Slider(value: $brushWidth, in: 0.005...0.12) }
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
                                        .frame(width: 72, height: 72).clipped().cornerRadius(8)
                                }
                                Text(Editor.title(name)).font(.caption2).lineLimit(1).frame(width: 76)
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

    private func geometry(_ change: (inout EditState) -> Void) {
        editor.checkpoint()
        var s = editor.state
        change(&s)
        s.strokes = []
        editor.state = s
    }
}
