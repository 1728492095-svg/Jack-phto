import Foundation
import CoreGraphics
import CoreML

func check(_ ok: Bool, _ name: String) {
    if ok { print("PASS \(name)") } else { print("FAIL \(name)"); exit(1) }
}

// 灰绿色背景，中间一个红色方块
func picture() -> Bitmap {
    let w = 800, h = 600
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: Bitmap.space, bitmapInfo: Bitmap.info)!
    ctx.setFillColor(red: 0.4, green: 0.6, blue: 0.4, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 350, y: 100, width: 100, height: 100))   // CG 坐标，图片里靠下
    return Bitmap(ctx.makeImage()!)
}
func pixel(_ b: Bitmap, _ x: Int, _ y: Int) -> (Int, Int, Int) {
    let i = (y * b.width + x) * 4
    return (Int(b.pixels[i]), Int(b.pixels[i + 1]), Int(b.pixels[i + 2]))
}

let image = picture()
check(pixel(image, 400, 450).0 > 200, "bitmap rows are top-down")
check(pixel(Bitmap(image.cgImage()), 400, 450).0 > 200, "bitmap round trip")

let pushed = Warp.apply([.push(center: CGPoint(x: 460, y: 450), delta: CGPoint(x: 30, y: 0), radius: 80)], to: image)
check(pixel(pushed, 465, 450).0 > 200, "push moves the edge")

var liquify = LiquifyStroke(image)
liquify.add(.push(center: CGPoint(x: 460, y: 450), delta: CGPoint(x: 30, y: 0), radius: 80))
check(pixel(liquify.result, 465, 450).0 > 200, "liquify moves the edge")
check(pixel(liquify.result, 100, 100) == pixel(image, 100, 100), "liquify leaves far pixels")

var paint = PaintStroke(start: image, target: Bitmap(image.cgImage()), strength: 1, keepEdges: false)
paint.dab(CGPoint(x: 0, y: 0), radius: 40)
check(pixel(paint.result, 5, 5) == pixel(image, 5, 5), "paint at the corner")

// AI 消除：涂掉红色方块
let source = URL(fileURLWithPath: CommandLine.arguments[1])
let compiled = try MLModel.compileModel(at: source)
let inpainter = try Inpainter(url: compiled)
let stroke = MaskStroke(points: [CGPoint(x: 370, y: 450), CGPoint(x: 430, y: 450)], radius: 90)
let result = try inpainter.run(image, strokes: [stroke])
let c = pixel(result, 400, 450)
print("center after erase: \(c)")
check(c.0 < 160 && c.1 > 100, "AI erase removes the red square")
check(pixel(result, 50, 50) == pixel(image, 50, 50), "AI erase leaves far pixels")

// 选区
let red = Mask.wand(image, at: CGPoint(x: 400, y: 450), tolerance: 30)
check(red.bounds() == CGRect(x: 350, y: 400, width: 100, height: 100), "wand selects the square")
check(red.inverted().data[450 * 800 + 400] == 0, "invert")
let box = Mask.path(CGPath(rect: CGRect(x: 0, y: 0, width: 50, height: 20), transform: nil), width: 800, height: 600)
check(box.bounds() == CGRect(x: 0, y: 0, width: 50, height: 20), "rect selection is top-down")
check(red.combined(with: box, .add).bounds() == CGRect(x: 0, y: 0, width: 450, height: 500), "add to selection")
check(red.combined(with: red, .subtract).bounds() == nil, "subtract from selection")
check(red.feathered(5).data[450 * 800 + 400] == 255, "feather keeps the middle")
let cut = red.cut(image)
check(cut.pixels[3] == 0 && pixel(cut, 400, 450).0 > 200, "cut out keeps only the selection")
let erased = try inpainter.run(image, selection: red)
check(pixel(erased, 400, 450).0 < 160, "AI erase with a selection")

// 图层
let patch = red.cut(image).cgImage().cropping(to: CGRect(x: 350, y: 400, width: 100, height: 100))!
var layer = Layer(name: "t", image: patch, center: CGPoint(x: 100, y: 50))
let flat = Bitmap(Layer.flatten(image.cgImage(), [layer]))
check(pixel(flat, 100, 50).0 > 200 && pixel(flat, 100, 550).0 < 150, "layer lands where placed")
layer.visible = false
check(pixel(Bitmap(Layer.flatten(image.cgImage(), [layer])), 100, 50) == pixel(image, 100, 50), "hidden layer")
layer.visible = true
layer.blend = .multiply
check(pixel(Bitmap(Layer.flatten(image.cgImage(), [layer])), 100, 50).1 < 10, "multiply blend")
layer.scale = 2
check(abs(layer.local(CGPoint(x: 100, y: 50)).x - 50) < 0.1, "layer local coordinates")
check(pixel(image.shifted(300, 400), 100, 50).0 > 200, "clone offset")
