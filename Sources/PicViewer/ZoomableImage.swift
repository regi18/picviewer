import AppKit
import SwiftUI

enum ZoomCommand {
    case zoomIn, zoomOut, toFit, actualSize
}

/// The picture in a scroll view, so it can be pinched, smart-zoomed (double-tap with two fingers), zoomed from the
/// keyboard, and panned by scrolling or dragging. It starts fitted to the window, never blown up past its real size,
/// and stays fitted while the window resizes until it is zoomed.
struct ZoomableImage: NSViewRepresentable {
    let image: CGImage
    /// The picture's full size in pixels, upright. The decoded image may be smaller (scaled to the screen) until
    /// zooming in asks for every pixel.
    let pixelSize: CGSize
    /// A new picture starts fitted again; the same picture decoded sharper keeps its zoom.
    let identity: URL?
    let model: ViewerModel

    func makeNSView(context: Context) -> ImageScrollView {
        let view = ImageScrollView()
        view.onNeedsDetail = { [weak model] in model?.loadFullResolution() }
        view.swipe.connect(to: model, in: view)
        view.onPinch = { [weak model] in model?.finishSwipe() }
        model.zoomHandler = { [weak view] command in view?.zoom(command) }
        return view
    }

    func updateNSView(_ view: ImageScrollView, context: Context) {
        view.show(image, pixelSize: pixelSize, identity: identity)
    }

    static func dismantleNSView(_ view: ImageScrollView, coordinator: ()) {
        view.onNeedsDetail = nil
        view.onPinch = nil
        view.swipe.onChange = nil
        view.swipe.onEnd = nil
    }
}

final class ImageScrollView: NSScrollView {
    var onNeedsDetail: (() -> Void)?
    let swipe = SwipeTracker()
    /// A pinch began: a swipe still sliding home lands at once, so the pinch zooms the new picture.
    var onPinch: (() -> Void)?

    private let canvas = ImageLayerView()
    private var isPinching = false
    private var pixelSize = CGSize(width: 1, height: 1)
    private var identity: URL?
    private var image: CGImage?
    /// True until the picture is zoomed; while true, it follows the window's size.
    private var fitsWindow = true
    private static let maxPixelsPerScreenPixel: CGFloat = 8

    init() {
        super.init(frame: .zero)
        contentView = CenteringClipView()
        contentView.drawsBackground = false
        drawsBackground = false
        documentView = canvas
        allowsMagnification = true
        hasHorizontalScroller = true
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        horizontalScrollElasticity = .automatic
        verticalScrollElasticity = .automatic
        NotificationCenter.default.addObserver(self, selector: #selector(willMagnify), name: NSScrollView.willStartLiveMagnifyNotification, object: self)
        NotificationCenter.default.addObserver(self, selector: #selector(didMagnify), name: NSScrollView.didEndLiveMagnifyNotification, object: self)

        // Swiping turns to the next picture only while the picture's whole width is on screen. Zoomed in, the
        // fingers pan it instead; pinch out (or double-click) first to move on.
        swipe.canStart = { [unowned self] _ in fitsWidth && !isPinching }
        swipe.holdsUndecided = { [unowned self] in fitsWidth && fitsHeight }
    }

    private var fitsWidth: Bool { canvas.frame.width <= contentView.bounds.width + 1 }
    private var fitsHeight: Bool { canvas.frame.height <= contentView.bounds.height + 1 }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var backingScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    /// The picture's size in points at 100%, one image pixel to one screen pixel.
    private var naturalSize: CGSize {
        CGSize(width: pixelSize.width / backingScale, height: pixelSize.height / backingScale)
    }

    private var fitMagnification: CGFloat {
        let natural = naturalSize
        guard natural.width > 0, natural.height > 0, bounds.width > 0, bounds.height > 0 else { return 1 }
        return min(1, bounds.width / natural.width, bounds.height / natural.height)
    }

    func show(_ image: CGImage, pixelSize: CGSize, identity: URL?) {
        // Trust the full size only when it has the decoded image's shape: right after a rotation the two can
        // briefly disagree, and the picture must never be drawn stretched.
        let decoded = CGSize(width: image.width, height: image.height)
        let sameShape = pixelSize.width > 0 && pixelSize.height > 0
            && abs(pixelSize.width / pixelSize.height - decoded.width / decoded.height) < 0.02 * decoded.width / decoded.height
        let size = sameShape && pixelSize.width >= decoded.width ? pixelSize : decoded

        let oldSize = pixelSize
        let sameAspect = abs(size.width / size.height - oldSize.width / oldSize.height) < 0.02 * size.width / size.height
        // A new picture, or this one turned, starts fitted. The same picture whose full size has only just been
        // read (or a sharper decode of it) keeps its zoom: resetting then would undo a pinch begun a moment ago.
        let rescale = identity == self.identity && sameAspect && size != oldSize && !fitsWindow
        if identity != self.identity || !sameAspect { fitsWindow = true }
        self.identity = identity
        if image !== self.image {
            self.image = image
            canvas.image = image
        }
        self.pixelSize = size
        if rescale {
            keepOnScreenSize(scaling: size.width / oldSize.width)
        } else {
            layoutPicture()
        }
    }

    /// The picture's natural size changed by `ratio`: grow the canvas and shrink the zoom to match, so the picture
    /// stays just as it was on screen, around the same middle.
    private func keepOnScreenSize(scaling ratio: CGFloat) {
        let middle = CGPoint(x: contentView.bounds.midX * ratio, y: contentView.bounds.midY * ratio)
        let zoom = magnification / ratio
        canvas.frame = CGRect(origin: .zero, size: naturalSize)
        let fit = fitMagnification
        minMagnification = fit
        maxMagnification = max(fit, Self.maxPixelsPerScreenPixel)
        setMagnification(min(max(zoom, fit), maxMagnification), centeredAt: middle)
        fitsWindow = abs(magnification - fit) < 0.001
        pictureZoomChanged()
    }

    private func layoutPicture() {
        let natural = naturalSize
        if canvas.frame.size != natural { canvas.frame = CGRect(origin: .zero, size: natural) }
        let fit = fitMagnification
        minMagnification = fit
        maxMagnification = max(fit, Self.maxPixelsPerScreenPixel)
        if fitsWindow, abs(magnification - fit) > 0.0001 { magnification = fit }
        pictureZoomChanged()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutPicture()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutPicture()
    }

    /// A pinch calls off any swipe under way: the two never happen at once.
    @objc private func willMagnify() {
        isPinching = true
        // No longer fitted from the first moment of the pinch, so nothing re-fits the picture under the fingers.
        fitsWindow = false
        swipe.cancel()
        onPinch?()
    }

    @objc private func didMagnify() {
        isPinching = false
        fitsWindow = abs(magnification - fitMagnification) < 0.001
        pictureZoomChanged()
    }

    override var magnification: CGFloat {
        didSet { pictureZoomChanged() }
    }

    override func magnify(with event: NSEvent) {
        swipe.cancel()
        if event.phase.contains(.began) { onPinch?() }
        super.magnify(with: event)
        pictureZoomChanged()
    }

    /// Hand cursor, sharp pixels when zoomed far in, and the full-size picture once the screen one runs out of pixels.
    private func pictureZoomChanged() {
        let canPan = canvas.frame.width * magnification > bounds.width + 1 || canvas.frame.height * magnification > bounds.height + 1
        documentCursor = canPan ? .openHand : nil
        let screenPixelsPerImagePixel = magnification * naturalSize.width * backingScale / max(1, CGFloat(image?.width ?? 1))
        canvas.showsPixels = screenPixelsPerImagePixel >= 3
        if let image, CGFloat(image.width) < pixelSize.width, screenPixelsPerImagePixel > 1.05 {
            onNeedsDetail?()
        }
    }

    // MARK: Zooming

    func zoom(_ command: ZoomCommand) {
        let fit = fitMagnification
        let steps: [CGFloat] = [0.0625, 0.125, 0.25, 0.33, 0.5, 0.67, 0.75, 1, 1.5, 2, 3, 4, 6, 8]
        let target: CGFloat
        switch command {
        case .toFit: target = fit
        case .actualSize: target = 1
        case .zoomIn: target = steps.first { $0 > magnification * 1.01 } ?? maxMagnification
        case .zoomOut: target = steps.last { $0 < magnification * 0.99 } ?? fit
        }
        setZoom(min(max(target, fit), maxMagnification), centeredAt: nil)
    }

    private func setZoom(_ value: CGFloat, centeredAt point: CGPoint?) {
        let centre = point ?? CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            animator().setMagnification(value, centeredAt: centre)
        } completionHandler: { [weak self] in
            self?.didMagnify()
        }
        fitsWindow = abs(value - fitMagnification) < 0.001
    }

    /// Two-finger double-tap: in to 100% (or twice the fit, for a picture smaller than the window) where the
    /// fingers are, and back out to fit.
    override func smartMagnify(with event: NSEvent) {
        let point = canvas.convert(event.locationInWindow, from: nil)
        let fit = fitMagnification
        if fitsWindow {
            setZoom(min(maxMagnification, max(1, fit * 2)), centeredAt: point)
        } else {
            setZoom(fit, centeredAt: point)
        }
    }

    // MARK: Mouse

    /// A sideways two-finger swipe drags the picture towards the next one while the whole width is on screen;
    /// zoomed in, scrolling pans.
    override func scrollWheel(with event: NSEvent) {
        if !isPinching, swipe.handle(event) { return }
        super.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        // Double-click goes back to fit when zoomed, and toggles full screen when already fitted.
        if event.clickCount == 2 {
            if fitsWindow { window?.toggleFullScreen(nil) } else { zoom(.toFit) }
            return
        }
        guard documentCursor != nil else { return super.mouseDown(with: event) }
        NSCursor.closedHand.push()
        defer { NSCursor.pop() }
        // Drag to pan, like Preview's hand tool.
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]), next.type == .leftMouseDragged {
            var origin = contentView.bounds.origin
            origin.x -= next.deltaX / magnification
            origin.y += (contentView.isFlipped ? -next.deltaY : next.deltaY) / magnification
            let constrained = contentView.constrainBoundsRect(CGRect(origin: origin, size: contentView.bounds.size))
            contentView.scroll(to: constrained.origin)
            reflectScrolledClipView(contentView)
        }
    }
}

/// Keeps a picture smaller than the window in the middle instead of the bottom-left corner.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView?.frame else { return rect }
        if rect.width > document.width { rect.origin.x = (document.width - rect.width) / 2 }
        if rect.height > document.height { rect.origin.y = (document.height - rect.height) / 2 }
        return rect
    }
}

/// Draws the picture through Core Animation, which samples the full image at whatever zoom the scroll view sets.
private final class ImageLayerView: NSView {
    var image: CGImage? {
        didSet { layer?.contents = image }
    }

    var showsPixels = false {
        didSet {
            guard showsPixels != oldValue else { return }
            layer?.magnificationFilter = showsPixels ? .nearest : .linear
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.contentsGravity = .resize
        layer?.minificationFilter = .trilinear
        layer?.magnificationFilter = .linear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
}
