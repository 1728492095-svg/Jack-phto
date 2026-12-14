import Foundation
import CoreGraphics
import CoreImage
import Vision

struct FaceParams: Equatable {
    var slim = 0.0, eyes = 0.0, nose = 0.0, mouth = 0.0, smooth = 0.0, white = 0.0
    var isZero: Bool { self == FaceParams() }
}

struct Face {                        // 坐标：图片像素，左上角原点
    var box: CGRect
    var contour, leftEye, rightEye, nose, lips, leftBrow, rightBrow: [CGPoint]

    static func detect(_ image: CGImage) -> [Face] {
        let request = VNDetectFaceLandmarksRequest()
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) }
        catch { return [] }
        let size = CGSize(width: image.width, height: image.height)
        return (request.results ?? []).compactMap { face in
            guard let marks = face.landmarks else { return nil }
            func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
                (region?.pointsInImage(imageSize: size) ?? []).map { CGPoint(x: $0.x, y: size.height - $0.y) }
            }
            let b = face.boundingBox
            return Face(box: CGRect(x: b.minX * size.width, y: (1 - b.maxY) * size.height,
                                    width: b.width * size.width, height: b.height * size.height),
                        contour: points(marks.faceContour), leftEye: points(marks.leftEye),
                        rightEye: points(marks.rightEye), nose: points(marks.nose),
                        lips: points(marks.outerLips), leftBrow: points(marks.leftEyebrow),
                        rightBrow: points(marks.rightEyebrow))
        }
    }

    private static func center(_ p: [CGPoint]) -> CGPoint {
        let n = CGFloat(max(p.count, 1))
        return CGPoint(x: p.reduce(0) { $0 + $1.x } / n, y: p.reduce(0) { $0 + $1.y } / n)
    }

    private static func span(_ p: [CGPoint]) -> Double {
        let xs = p.map { $0.x }
        return Double((xs.max() ?? 0) - (xs.min() ?? 0))
    }

    func warps(_ f: FaceParams) -> [Warp] {
        var list: [Warp] = []
        let middle = nose.isEmpty ? CGPoint(x: box.midX, y: box.midY) : Self.center(nose)
        if f.slim != 0, contour.count > 6 {
            let n = contour.count - 1
            for t in [0.15, 0.27, 0.39, 0.61, 0.73, 0.85] {
                let p = contour[Int((Double(n) * t).rounded())]
                let k = CGFloat(0.07 * f.slim)
                list.append(.push(center: p, delta: CGPoint(x: (middle.x - p.x) * k, y: (middle.y - p.y) * k * 0.4),
                                  radius: Double(box.width) * 0.32))
            }
        }
        for eye in [leftEye, rightEye] where f.eyes != 0 && !eye.isEmpty {
            list.append(.zoom(center: Self.center(eye), radius: Self.span(eye) * 1.5,
                              amount: 0.28 * f.eyes, horizontalOnly: false))
        }
        if f.nose != 0, !nose.isEmpty {
            list.append(.zoom(center: middle, radius: Self.span(nose) * 1.3,
                              amount: -0.28 * f.nose, horizontalOnly: true))
        }
        if f.mouth != 0, !lips.isEmpty {
            list.append(.zoom(center: Self.center(lips), radius: Self.span(lips) * 0.9,
                              amount: 0.22 * f.mouth, horizontalOnly: false))
        }
        return list
    }

    // 皮肤区域：脸部椭圆，去掉眼睛、眉毛和嘴
    private func drawMask(_ ctx: CGContext) {
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fillEllipse(in: CGRect(x: box.minX, y: box.minY - box.height * 0.2,
                                   width: box.width, height: box.height * 1.2))
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.setStrokeColor(gray: 0, alpha: 1)
        ctx.setLineWidth(box.width * 0.04)
        ctx.setLineJoin(.round)
        for part in [leftEye, rightEye, leftBrow, rightBrow, lips] where part.count > 2 {
            ctx.addLines(between: part)
            ctx.closePath()
            ctx.drawPath(using: .fillStroke)
        }
    }

    // 磨皮 + 美白 + 五官变形
    static func retouch(_ image: CGImage, faces: [Face], params: FaceParams, context: CIContext) -> CGImage {
        if params.isZero || faces.isEmpty { return image }
        var bitmap = Bitmap(image)
        let source = CIImage(cgImage: image)
        let w = bitmap.width, h = bitmap.height

        if params.smooth > 0 || params.white > 0 {
            let mask = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                 space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            mask.translateBy(x: 0, y: CGFloat(h))
            mask.scaleBy(x: 1, y: -1)
            faces.forEach { $0.drawMask(mask) }
            let bytes = mask.data!.bindMemory(to: UInt8.self, capacity: w * h)
            let faceWidth = faces.map { $0.box.width }.max() ?? 100

            func pass(_ target: CIImage, strength: Double, keepEdges: Bool) {
                guard strength > 0,
                      let t = context.createCGImage(target, from: source.extent) else { return }
                var stroke = PaintStroke(start: bitmap, target: Bitmap(t), strength: 1, keepEdges: keepEdges)
                for i in 0..<(w * h) where bytes[i] > 0 {
                    stroke.blend(i, Float(strength) * Float(bytes[i]) / 255)
                }
                bitmap = stroke.result
            }
            pass(source.clampedToExtent().applyingGaussianBlur(sigma: Double(faceWidth) / 70).cropped(to: source.extent),
                 strength: params.smooth, keepEdges: true)
            let smoothed = CIImage(cgImage: bitmap.cgImage())
            pass(smoothed.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.4])
                    .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.88]),
                 strength: params.white, keepEdges: false)
        }
        return Warp.apply(faces.flatMap { $0.warps(params) }, to: bitmap).cgImage()
    }
}
