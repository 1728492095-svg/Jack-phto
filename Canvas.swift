import SwiftUI
import UIKit

enum CanvasMode { case view, brush, swipe, layer }

// 可双指缩放移动的画布，单指用来涂抹或滑动微调
struct Canvas: UIViewRepresentable {
    var image: CGImage
    var mode: CanvasMode
    var masks: [MaskStroke]
    var overlay: CGImage?                          // 选区蒙层
    var outline: [CGPoint]                         // 当前图层边框
    var preview: [CGPoint]                         // 正在画的选区轮廓
    var began: (CGPoint, Double) -> Void          // 图片坐标，缩放比例
    var moved: (CGPoint, Double, CGFloat) -> Void // 图片坐标，缩放比例，手指横向位移
    var ended: () -> Void
    var pinched: (CGFloat, CGFloat) -> Void        // 缩放倍数，旋转增量

    func makeUIView(context: Context) -> CanvasView { CanvasView() }

    func updateUIView(_ view: CanvasView, context: Context) {
        view.began = began
        view.moved = moved
        view.ended = ended
        view.pinched = pinched
        view.set(image: image, mode: mode, masks: masks)
        view.decorate(overlay: overlay, outline: outline, preview: preview)
    }
}

final class CanvasView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    var began: ((CGPoint, Double) -> Void)?
    var moved: ((CGPoint, Double, CGFloat) -> Void)?
    var ended: (() -> Void)?
    var pinched: ((CGFloat, CGFloat) -> Void)?

    private let scroll = UIScrollView()
    private let imageView = UIImageView()
    private let maskLayer = CALayer()
    private let selectionView = UIImageView()
    private let outlineLayer = CAShapeLayer()
    private var pinch: UIPinchGestureRecognizer!
    private var rotate: UIRotationGestureRecognizer!
    private var drag: UIPanGestureRecognizer!
    private var tap: UITapGestureRecognizer!
    private var mode = CanvasMode.view
    private var fittedFor = CGSize.zero
    private var fittedImage = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        scroll.delegate = self
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.delaysContentTouches = false
        addSubview(scroll)
        scroll.addSubview(imageView)
        // 透明部分显示灰白格子
        let checker = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { ctx in
            UIColor(white: 0.35, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
            UIColor(white: 0.5, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
            ctx.fill(CGRect(x: 20, y: 20, width: 20, height: 20))
        }
        imageView.backgroundColor = UIColor(patternImage: checker)
        imageView.addSubview(selectionView)
        imageView.layer.addSublayer(maskLayer)
        outlineLayer.fillColor = nil
        outlineLayer.strokeColor = UIColor.systemYellow.cgColor
        imageView.layer.addSublayer(outlineLayer)
        pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinchedLayer))
        rotate = UIRotationGestureRecognizer(target: self, action: #selector(rotatedLayer))
        for g in [pinch!, rotate!] as [UIGestureRecognizer] {
            g.delegate = self
            scroll.addGestureRecognizer(g)
        }
        drag = UIPanGestureRecognizer(target: self, action: #selector(dragged))
        drag.maximumNumberOfTouches = 1
        scroll.addGestureRecognizer(drag)
        tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        scroll.addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(image: CGImage, mode: CanvasMode, masks: [MaskStroke]) {
        self.mode = mode
        drag.isEnabled = mode != .view
        tap.isEnabled = mode == .brush
        pinch.isEnabled = mode == .layer
        rotate.isEnabled = mode == .layer
        scroll.pinchGestureRecognizer?.isEnabled = mode != .layer
        scroll.panGestureRecognizer.minimumNumberOfTouches = mode == .view ? 1 : 2
        imageView.image = UIImage(cgImage: image)
        let size = CGSize(width: image.width, height: image.height)
        if size != fittedImage { setNeedsLayout() }
        drawMasks(masks)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g === pinch && other === rotate) || (g === rotate && other === pinch)
    }

    @objc private func pinchedLayer(_ g: UIPinchGestureRecognizer) {
        if g.state == .began { began?(.zero, -1) }
        if g.state == .changed { pinched?(g.scale, 0); g.scale = 1 }
    }

    @objc private func rotatedLayer(_ g: UIRotationGestureRecognizer) {
        if g.state == .began { began?(.zero, -1) }
        if g.state == .changed { pinched?(1, g.rotation); g.rotation = 0 }
    }

    func decorate(overlay: CGImage?, outline: [CGPoint], preview: [CGPoint]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionView.image = overlay.map { UIImage(cgImage: $0) }
        selectionView.frame = CGRect(origin: .zero, size: imageView.image?.size ?? .zero)
        let path = UIBezierPath()
        for points in [outline, preview] {
            guard let first = points.first else { continue }
            path.move(to: first)
            points.dropFirst().forEach { path.addLine(to: $0) }
            path.close()
        }
        outlineLayer.path = path.cgPath
        updateOutlineWidth()
        CATransaction.commit()
    }

    private func updateOutlineWidth() {
        let width = 2 / max(scroll.zoomScale, 0.01)
        outlineLayer.lineWidth = width
        outlineLayer.lineDashPattern = [NSNumber(value: Double(width * 3)), NSNumber(value: Double(width * 2))]
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scroll.frame = bounds
        guard let size = imageView.image?.size, bounds.width > 0, bounds.height > 0 else { return }
        if size != fittedImage || bounds.size != fittedFor {
            fittedImage = size
            fittedFor = bounds.size
            scroll.minimumZoomScale = 0.01
            scroll.maximumZoomScale = 100
            scroll.zoomScale = 1
            imageView.frame = CGRect(origin: .zero, size: size)
            scroll.contentSize = size
            let fit = min(bounds.width / size.width, bounds.height / size.height)
            scroll.minimumZoomScale = fit
            scroll.maximumZoomScale = fit * 10
            scroll.zoomScale = fit
            maskLayer.frame = imageView.bounds
        }
        center()
    }

    private func center() {
        let x = max(0, (scroll.bounds.width - imageView.frame.width) / 2)
        let y = max(0, (scroll.bounds.height - imageView.frame.height) / 2)
        scroll.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { center(); updateOutlineWidth() }

    private func drawMasks(_ masks: [MaskStroke]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        maskLayer.opacity = 0.5
        for stroke in masks {
            guard let first = stroke.points.first else { continue }
            let path = UIBezierPath()
            path.move(to: first)
            stroke.points.forEach { path.addLine(to: $0) }
            let layer = CAShapeLayer()
            layer.path = path.cgPath
            layer.strokeColor = UIColor.red.cgColor
            layer.fillColor = nil
            layer.lineWidth = CGFloat(stroke.radius * 2)
            layer.lineCap = .round
            layer.lineJoin = .round
            maskLayer.addSublayer(layer)
        }
        CATransaction.commit()
    }

    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: imageView)
        let zoom = Double(scroll.zoomScale)
        switch g.state {
        case .began:
            let t = g.translation(in: imageView)
            began?(CGPoint(x: p.x - t.x, y: p.y - t.y), zoom)
            moved?(p, zoom, g.translation(in: self).x)
        case .changed:
            moved?(p, zoom, g.translation(in: self).x)
        case .ended, .cancelled, .failed:
            ended?()
        default:
            break
        }
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        began?(g.location(in: imageView), Double(scroll.zoomScale))
        ended?()
    }
}
