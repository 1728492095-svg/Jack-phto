import SwiftUI
import UIKit

// 生成文字、纯色等图片
enum Art {
    static func components(_ color: Color) -> [CGFloat] {
        var r: CGFloat = 1, g: CGFloat = 1, b: CGFloat = 1, a: CGFloat = 1
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b]
    }

    static func render(_ width: CGFloat, _ height: CGFloat, _ draw: (CGContext) -> Void) -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: CGSize(width: max(1, width.rounded()), height: max(1, height.rounded())),
                                       format: format).image { draw($0.cgContext) }.cgImage!
    }

    static func solid(_ color: UIColor, width: Int, height: Int) -> CGImage {
        render(CGFloat(width), CGFloat(height)) {
            $0.setFillColor(color.cgColor)
            $0.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    static func text(_ text: String, color: [CGFloat], size: CGFloat) -> CGImage {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.boldSystemFont(ofSize: size),
            .foregroundColor: UIColor(red: color[0], green: color[1], blue: color[2], alpha: 1)
        ]
        let box = (text as NSString).size(withAttributes: attrs)
        return render(box.width + size * 0.2, box.height + size * 0.2) { _ in
            (text as NSString).draw(at: CGPoint(x: size * 0.1, y: size * 0.1), withAttributes: attrs)
        }
    }

    // 图片按“填满”方式画进格子
    static func fill(_ image: CGImage, in rect: CGRect, _ ctx: CGContext) {
        ctx.saveGState()
        ctx.clip(to: rect)
        let k = max(rect.width / CGFloat(image.width), rect.height / CGFloat(image.height))
        let w = CGFloat(image.width) * k, h = CGFloat(image.height) * k
        UIImage(cgImage: image).draw(in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
        ctx.restoreGState()
    }
}

enum Template: String, CaseIterable {
    case polaroid = "拍立得", movie = "电影感", magazine = "杂志封面", birthday = "生日贺卡"
    case border = "朋友圈白边", idBlue = "证件照·蓝", idRed = "证件照·红", idWhite = "证件照·白"

    var background: UIColor? {
        switch self {
        case .idBlue: return UIColor(red: 0.26, green: 0.56, blue: 0.86, alpha: 1)
        case .idRed: return UIColor(red: 0.84, green: 0.11, blue: 0.14, alpha: 1)
        case .idWhite: return .white
        default: return nil
        }
    }

    private static func label(_ text: String, _ size: CGFloat, _ x: CGFloat, _ y: CGFloat,
                              _ color: [CGFloat] = [1, 1, 1]) -> Layer {
        Layer(name: "文字", image: Art.text(text, color: color, size: size), center: CGPoint(x: x, y: y),
              text: text, textColor: color)
    }

    private static func sticker(_ emoji: String, _ size: CGFloat, _ x: CGFloat, _ y: CGFloat) -> Layer {
        Layer(name: "贴纸 \(emoji)", image: Art.text(emoji, color: [1, 1, 1], size: size), center: CGPoint(x: x, y: y))
    }

    // 返回新画布和可编辑的图层
    func make(_ photo: CGImage) -> (CGImage, [Layer]) {
        let W: CGFloat = 1500
        let ratio = CGFloat(photo.height) / CGFloat(photo.width)
        switch self {
        case .polaroid:
            let side = W * 0.9, h = side * min(ratio, 1.4), H = h + W * 0.3
            let base = Art.render(W, H) { ctx in
                ctx.setFillColor(UIColor.white.cgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
                Art.fill(photo, in: CGRect(x: W * 0.05, y: W * 0.05, width: side, height: h), ctx)
            }
            return (base, [Self.label("那一天", W * 0.08, W / 2, H - W * 0.12, [0.2, 0.2, 0.2])])
        case .movie:
            let h = W / 2.35, bar = W * 0.12, H = h + bar * 2
            let base = Art.render(W, H) { ctx in
                ctx.setFillColor(UIColor.black.cgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
                Art.fill(photo, in: CGRect(x: 0, y: bar, width: W, height: h), ctx)
            }
            return (base, [Self.label("故事从这里开始", W * 0.04, W / 2, H - bar / 2)])
        case .magazine:
            let H = W * 4 / 3
            let base = Art.render(W, H) { ctx in
                Art.fill(photo, in: CGRect(x: 0, y: 0, width: W, height: H), ctx)
            }
            return (base, [Self.label("JACK", W * 0.3, W / 2, H * 0.12),
                           Self.label("十二月特刊", W * 0.055, W * 0.24, H * 0.82),
                           Self.label("今日主角", W * 0.09, W * 0.3, H * 0.9)])
        case .birthday:
            let H = W * 4 / 3
            let base = Art.render(W, H) { ctx in
                ctx.setFillColor(UIColor(red: 1, green: 0.82, blue: 0.86, alpha: 1).cgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
                let circle = CGRect(x: W * 0.12, y: H * 0.18, width: W * 0.76, height: W * 0.76)
                ctx.saveGState()
                ctx.addEllipse(in: circle)
                ctx.clip()
                Art.fill(photo, in: circle, ctx)
                ctx.restoreGState()
            }
            return (base, [Self.label("生日快乐", W * 0.13, W / 2, H * 0.84, [0.85, 0.2, 0.4]),
                           Self.sticker("🎂", W * 0.14, W * 0.18, H * 0.1),
                           Self.sticker("🎉", W * 0.14, W * 0.82, H * 0.1)])
        case .border:
            let base = Art.render(W, W) { ctx in
                ctx.setFillColor(UIColor.white.cgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: W, height: W))
                let k = min(W * 0.9 / CGFloat(photo.width), W * 0.9 / CGFloat(photo.height))
                let w = CGFloat(photo.width) * k, h = CGFloat(photo.height) * k
                UIImage(cgImage: photo).draw(in: CGRect(x: (W - w) / 2, y: (W - h) / 2, width: w, height: h))
            }
            return (base, [])
        case .idBlue, .idRed, .idWhite:
            return (idPhoto(photo), [])
        }
    }

    // 抠出人像，按人脸位置摆放到 1 寸比例（25×35mm）的画布
    private func idPhoto(_ photo: CGImage) -> CGImage {
        let W: CGFloat = 590, H: CGFloat = 826
        let person = Mask.subject(photo).map { $0.cut(Bitmap(photo)).cgImage() } ?? photo
        let face = Face.detect(photo).first?.box
        return Art.render(W, H) { ctx in
            ctx.setFillColor((background ?? .white).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
            if let face {
                let k = H * 0.45 / face.height
                UIImage(cgImage: person).draw(in: CGRect(x: W / 2 - face.midX * k, y: H * 0.45 - face.midY * k,
                                                         width: CGFloat(person.width) * k, height: CGFloat(person.height) * k))
            } else {
                Art.fill(person, in: CGRect(x: 0, y: 0, width: W, height: H), ctx)
            }
        }
    }

    // 2～9 张照片拼图
    static func collage(_ photos: [CGImage]) -> CGImage {
        let n = min(photos.count, 9)
        let columns = n <= 2 ? 1 : (n <= 4 ? 2 : 3)
        let rows = (n + columns - 1) / columns
        let W: CGFloat = 1500, gap: CGFloat = 16
        let cell = (W - gap * CGFloat(columns + 1)) / CGFloat(columns)
        let cellH = n <= 2 ? cell * 0.75 : cell
        let H = cellH * CGFloat(rows) + gap * CGFloat(rows + 1)
        return Art.render(W, H) { ctx in
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
            for i in 0..<n {
                let row = i / columns
                // 最后一行不满时居中
                let inRow = min(columns, n - row * columns)
                let left = (W - CGFloat(inRow) * cell - CGFloat(inRow - 1) * gap) / 2
                Art.fill(photos[i], in: CGRect(x: left + CGFloat(i % columns) * (cell + gap),
                                               y: gap + CGFloat(row) * (cellH + gap), width: cell, height: cellH), ctx)
            }
        }
    }
}
