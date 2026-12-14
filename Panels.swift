import SwiftUI
import PhotosUI

let stickers = ["😀", "😂", "🥰", "😎", "🤩", "😭", "❤️", "✨", "⭐️", "🔥", "🎉", "🎂", "🌸", "🌈", "☀️", "🌙",
                "❄️", "🎄", "🎁", "👑", "🕶️", "🎀", "🐱", "🐶", "🦋", "🍓", "☕️", "📷", "💯", "👍", "✌️", "💬"]

extension ContentView {
    @ViewBuilder var panel: some View {
        switch tab {
        case .layers: layersPanel
        case .select: selectPanel
        case .template: templatePanel
        case .add: addPanel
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
            VStack(spacing: 10) {
                chips(Brush.allCases.map { $0.rawValue }, current: Brush.allCases.firstIndex(of: brush)!) {
                    brush = Brush.allCases[$0]
                    editor.cloneSource = nil
                }
                HStack { Text("笔刷"); Slider(value: $brushSize, in: 6...90) }
                HStack { Text("力度"); Slider(value: $strength, in: 0.1...1) }
                if brush == .paint { ColorPicker("画笔颜色", selection: $color) }
                if brush == .clone {
                    HStack {
                        Text(editor.cloneSource == nil ? "先点一下要复制的地方" : "现在涂抹要覆盖的地方")
                            .font(.caption).foregroundColor(.orange)
                        Spacer()
                        Button("重新取样") { editor.cloneSource = nil }
                    }
                }
                if editor.state.selection != nil {
                    Text("有选区：画笔只作用在选区内（液化除外）").font(.caption).foregroundColor(.secondary)
                }
            }
        case .adjust:
            VStack(spacing: 10) {
                parameterPanel
                if editor.state.selection != nil {
                    Button("只把当前调节用在选区") { editor.applyColorToSelection() }.buttonStyle(.bordered)
                }
            }
        case .face:
            VStack {
                parameterPanel
                if editor.faceCount == 0 {
                    Text("没有识别到人脸，可以用“修饰”里的液化手动调整").font(.caption).foregroundColor(.orange)
                }
            }
        case .effects: effectsPanel
        case .crop:
            VStack(spacing: 16) {
                HStack(spacing: 30) {
                    Button("旋转90°") { editor.transform(rotate: true) }
                    Button("镜像") { editor.transform(mirror: true) }
                }
                chips(["1:1", "4:3", "3:4", "16:9", "9:16"], current: -1) {
                    editor.transform(aspect: [1, 4.0 / 3, 0.75, 16.0 / 9, 9.0 / 16][$0])
                }
                Button("裁剪到选区") { editor.cropToSelection() }.disabled(editor.state.selection == nil)
                Text("自由裁剪：先在“选区”里画矩形").font(.caption).foregroundColor(.secondary)
            }
        }
    }

    private var layersPanel: some View {
        ScrollView {
            VStack(spacing: 8) {
                HStack {
                    PhotosPicker("＋图片", selection: $layerItem, matching: .images)
                    Spacer()
                    Button("＋颜色") { editor.addColorLayer(color) }
                    ColorPicker("", selection: $color).labelsHidden()
                    Spacer()
                    Button("合并全部") { editor.mergeAll() }.disabled(editor.state.layers.isEmpty)
                }
                ForEach(editor.state.layers.reversed()) { layer in
                    HStack {
                        Button {
                            editor.checkpoint()
                            editor.selected = layer.id
                            editor.update { $0.visible.toggle() }
                        } label: { Image(systemName: layer.visible ? "eye" : "eye.slash") }
                        Image(uiImage: UIImage(cgImage: layer.image)).resizable().scaledToFit().frame(width: 30, height: 30)
                        Text(layer.text ?? layer.name).lineLimit(1)
                        Spacer()
                    }
                    .padding(4)
                    .background(editor.selected == layer.id ? Color.yellow.opacity(0.25) : Color.white.opacity(0.08))
                    .cornerRadius(6)
                    .contentShape(Rectangle())
                    .onTapGesture { editor.selected = layer.id }
                }
                Text("背景图层").font(.caption).foregroundColor(.secondary)
                if let layer = editor.layer {
                    HStack {
                        Button("上移") { editor.move(by: 1) }
                        Spacer()
                        Button("下移") { editor.move(by: -1) }
                        Spacer()
                        Button("复制") { editor.duplicate() }
                        Spacer()
                        Button("删除", role: .destructive) { editor.deleteLayer() }
                    }
                    Picker("混合模式", selection: Binding(get: { layer.blend }, set: { value in
                        editor.checkpoint(); editor.update { $0.blend = value }
                    })) {
                        ForEach(Blend.allCases, id: \.self) { Text("混合：" + $0.rawValue) }
                    }
                    layerSlider("不透明", 0...1, get: { layer.opacity }, set: { v in editor.update { $0.opacity = v } })
                    layerSlider("大小", 0.05...4, get: { Double(layer.scale) }, set: { v in editor.update { $0.scale = CGFloat(v) } })
                    layerSlider("旋转", -3.15...3.15, get: { Double(layer.rotation) }, set: { v in editor.update { $0.rotation = CGFloat(v) } })
                    Toggle("橡皮擦（手指擦掉图层的部分）", isOn: $layerEraser)
                    if layerEraser { HStack { Text("笔刷"); Slider(value: $brushSize, in: 6...90) } }
                    Text("单指拖动图层，双指缩放和旋转").font(.caption).foregroundColor(.secondary)
                }
            }
        }
    }

    private var selectPanel: some View {
        VStack(spacing: 8) {
            chips(SelectTool.allCases.map { $0.rawValue }, current: SelectTool.allCases.firstIndex(of: tool)!) {
                tool = SelectTool.allCases[$0]
            }
            Picker("", selection: $combine) {
                ForEach(Combine.allCases, id: \.self) { Text($0.rawValue) }
            }.pickerStyle(.segmented)
            if tool == .wand { HStack { Text("容差"); Slider(value: $tolerance, in: 4...120) } }
            if tool == .paint { HStack { Text("笔刷"); Slider(value: $brushSize, in: 6...70) } }
            chips(["AI选主体", "全选", "反选", "羽化", "取消选区"], current: -1) {
                [editor.selectSubject, editor.selectAll, editor.invertSelection, editor.feather, editor.deselect][$0]()
            }
            if editor.state.selection != nil {
                chips(["抠成新图层", "删除成透明", "填充颜色", "虚化背景", "AI消除选区"], current: -1) {
                    switch $0 {
                    case 0: editor.copyToLayer()
                    case 1: editor.deleteSelection()
                    case 2: editor.fillSelection(color)
                    case 3: editor.blurOutside()
                    default: editor.erase(useSelection: true)
                    }
                }
                ColorPicker("填充颜色", selection: $color)
            }
        }
    }

    private var templatePanel: some View {
        VStack(spacing: 14) {
            chips(Template.allCases.map { $0.rawValue }, current: -1) { index in
                let template = Template.allCases[index]
                editor.snapshot { photo in
                    let (base, layers) = template.make(photo)
                    editor.replace(base: base, layers: layers)
                }
            }
            PhotosPicker("拼图：选 2～9 张照片", selection: $collageItems, maxSelectionCount: 9, matching: .images)
                .buttonStyle(.bordered)
            Text("模板里的文字可以在“图层”里拖动，在“文字贴纸”里修改。换一个模板前先点“撤销”。")
                .font(.caption).foregroundColor(.secondary)
        }
    }

    private var addPanel: some View {
        VStack(spacing: 10) {
            HStack {
                TextField("输入文字", text: $newText).textFieldStyle(.roundedBorder)
                Button("添加") { editor.addText(newText, color: color) }.disabled(newText.isEmpty)
            }
            ColorPicker("文字颜色", selection: $color)
            HStack {
                Button("改成上面的文字") { editor.checkpoint(); editor.editText(newText) }.disabled(newText.isEmpty)
                Spacer()
                Button("改成上面的颜色") { editor.checkpoint(); editor.editText(color: color) }
            }.disabled(editor.layer?.text == nil)
            chips(stickers, current: -1) { editor.addSticker(stickers[$0]) }
        }
    }

    var parameterPanel: some View {
        VStack(spacing: 10) {
            chips(parameters.map { $0.name }, current: selected) { selected = $0 }
            let item = parameters[min(selected, parameters.count - 1)]
            slider(item.name, item.key, item.range)
            Text("也可以直接在图片上左右滑动微调").font(.caption).foregroundColor(.secondary)
        }
    }

    func chips(_ names: [String], current: Int, pick: @escaping (Int) -> Void) -> some View {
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
        layerSlider(label, range, get: { editor.state[keyPath: key] }, set: { editor.state[keyPath: key] = $0 })
    }

    private func layerSlider(_ label: String, _ range: ClosedRange<Double>,
                             get: @escaping () -> Double, set: @escaping (Double) -> Void) -> some View {
        HStack {
            Text(label).frame(width: 70, alignment: .leading)
            Slider(value: Binding(get: get, set: set), in: range) { began in if began { editor.checkpoint() } }
        }
    }
}
