import AppKit
import CaptureCore
import ImageIO

/// Shows the latest live-view frame in a CALayer. Frames arrive on the SDK thread;
/// we keep only the newest ("latest frame wins") and decode/display it on the main thread.
final class FrameView: NSView {
    private let lock = NSLock()
    private var pending: (data: Data, arrival: UInt64)?
    private var drainScheduled = false

    /// Called on the main thread after each frame is put on screen:
    /// (arrival-to-display milliseconds, decode milliseconds, image size).
    var onDisplayed: ((Double, Double, CGSize) -> Void)?
    /// Frames replaced before they were shown.
    private(set) var droppedFrames = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        imageLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(imageLayer)
        setUpMarkers()
    }

    /// The picture lives in its own layer so it can be rotated inside the view.
    private let imageLayer = CALayer()

    /// Clockwise quarter turns (0...3) applied for display only; the camera is unaffected.
    var quarterTurns = 0 {
        didSet { quarterTurns = ((quarterTurns % 4) + 4) % 4; needsLayout = true }
    }

    // MARK: Mouse: pick the magnifier position

    /// Click at a point of the full picture, as fractions 0...1 of the unrotated image (origin top-left).
    var onClick: ((CGPoint) -> Void)?
    /// Double-click at a point of the full picture, in the same coordinates. Follows the `onClick` of each click.
    var onDoubleClick: ((CGPoint) -> Void)?
    /// Single click while magnified. Called only once it is clear no second click is coming.
    var onMagnifiedClick: (() -> Void)?
    /// Double-click while magnified.
    var onMagnifiedDoubleClick: (() -> Void)?
    private var pendingMagnifiedClick: DispatchWorkItem?
    private var imageSize = CGSize(width: 4, height: 3)

    /// The spot chosen by a click (gray corners). Kept until the next click.
    private(set) var placed: CGPoint?
    /// Mouse position in the view while it is over the picture (orange corners), else nil.
    private var hover: NSPoint?
    /// Corner box size as a fraction of the displayed picture (fixed; the power is not known until after the click).
    private let boxFraction: CGFloat = 1 / 9.4

    /// While magnified the picture already shows the chosen area, so the corner marks are hidden.
    var magnified = false {
        didSet {
            if !magnified { pendingMagnifiedClick?.cancel(); pendingMagnifiedClick = nil }
            needsLayout = true
            window?.invalidateCursorRects(for: self)
        }
    }

    /// True while something covers the picture: the normal cursor comes back and the mouse marks nothing.
    var covered = false {
        didSet {
            guard covered != oldValue else { return }
            if covered { hover = nil }
            updateMarkers()
            window?.invalidateCursorRects(for: self)
        }
    }

    /// False for a camera without a usable focus magnifier: no corner cursor, and the mouse pans the zoomed picture instead.
    var magnifierAvailable = true {
        didSet {
            guard magnifierAvailable != oldValue else { return }
            hover = nil
            placed = nil
            if magnifierAvailable { setZoom(1) }
            updateMarkers()
            window?.invalidateCursorRects(for: self)
        }
    }

    // MARK: On-screen zoom (cameras without a magnifier)

    /// The zoom steps, as multiples of the fitted picture.
    static let zoomSteps: [CGFloat] = [1, 1.5, 2, 3, 4, 6]
    /// On-screen zoom of the live view. Enlarges the frames the camera sends; no extra detail.
    private(set) var zoom: CGFloat = 1
    /// The picture point at the middle of the view while zoomed, as fractions of the unrotated picture.
    private var zoomCenter = CGPoint(x: 0.5, y: 0.5)
    /// Called on the main thread whenever the zoom changes.
    var onZoomChanged: ((CGFloat) -> Void)?
    private var dragStart: NSPoint?

    func zoomIn() { setZoom(Self.zoomSteps.first { $0 > zoom + 0.01 } ?? zoom) }
    func zoomOut() { setZoom(Self.zoomSteps.last { $0 < zoom - 0.01 } ?? 1) }

    func setZoom(_ z: CGFloat) {
        let z = min(max(z, 1), Self.zoomSteps.last ?? 1)
        if z == 1 { zoomCenter = CGPoint(x: 0.5, y: 0.5) }
        guard z != zoom else { return }
        zoom = z
        clampZoomCenter()
        needsLayout = true
        window?.invalidateCursorRects(for: self)
        onZoomChanged?(z)
    }

    /// Keeps the zoomed picture covering the area the whole picture fills when fitted.
    private func clampZoomCenter() {
        let m = 0.5 / zoom
        zoomCenter = CGPoint(x: min(max(zoomCenter.x, m), 1 - m), y: min(max(zoomCenter.y, m), 1 - m))
    }

    /// Where the picture's centre sits in the view, given the zoom and the point shown in the middle.
    private func zoomedPosition() -> CGPoint {
        let c = CGPoint(x: bounds.midX, y: bounds.midY), z = viewPoint(zoomCenter)
        return CGPoint(x: c.x - zoom * (z.x - c.x), y: c.y - zoom * (z.y - c.y))
    }

    /// Image fractions to a point in the view, allowing for the zoom.
    private func shownPoint(_ f: CGPoint) -> NSPoint {
        let v = viewPoint(f), pos = zoomedPosition()
        return NSPoint(x: pos.x + zoom * (v.x - bounds.midX), y: pos.y + zoom * (v.y - bounds.midY))
    }

    /// Drag while zoomed: move the picture with the mouse.
    private func pan(by d: NSPoint) {
        let c = NSPoint(x: bounds.midX, y: bounds.midY)
        let a = imagePoint(c), b = imagePoint(NSPoint(x: c.x - d.x / zoom, y: c.y - d.y / zoom))
        zoomCenter = CGPoint(x: zoomCenter.x + b.x - a.x, y: zoomCenter.y + b.y - a.y)
        clampZoomCenter()
        needsLayout = true
    }

    private let hoverLayer = CAShapeLayer()
    private let placedLayer = CAShapeLayer()
    private let cropLayer = CAShapeLayer()

    /// Shows the largest centred 4x5 frame. It is laid out on the unrotated picture, so it turns with it:
    /// landscape (5 wide, 4 high) at 0 and 180 degrees, portrait at 90 and 270. Hidden while magnified.
    var showCropGuide = false {
        didSet { if showCropGuide != oldValue { updateMarkers() } }
    }

    /// Where the 4x5 frame sits. Option-drag moves it, Option-double-click centres it; `onCropPositionChanged` reports
    /// each change.
    var cropPosition = CropPosition.centred {
        didSet { if cropPosition != oldValue { updateMarkers() } }
    }
    var onCropPositionChanged: ((CropPosition) -> Void)?
    /// The picture point under the mouse at the last step of an Option-drag of the 4x5 frame.
    private var cropDrag: CGPoint?

    private func setUpMarkers() {
        for (l, c) in [(placedLayer, NSColor.systemGray), (hoverLayer, NSColor.orange)] {
            l.fillColor = nil
            l.strokeColor = c.cgColor
            l.lineWidth = 2.5
            l.lineCap = .square
            l.zPosition = 10
            layer?.addSublayer(l)
        }
        cropLayer.fillColor = nil
        cropLayer.strokeColor = NSColor.orange.cgColor
        cropLayer.lineWidth = 1.5
        cropLayer.zPosition = 9
        layer?.addSublayer(cropLayer)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private static let invisibleCursor: NSCursor = {
        let img = NSImage(size: NSSize(width: 16, height: 16))
        return NSCursor(image: img, hotSpot: NSPoint(x: 8, y: 8))
    }()

    override func resetCursorRects() {
        guard !covered else { return }
        if !magnifierAvailable {
            if zoom > 1 { addCursorRect(bounds, cursor: .openHand) }
        } else if !magnified {
            addCursorRect(bounds, cursor: FrameView.invisibleCursor)
        }
    }

    /// Size of the displayed picture in view points, and the fit scale (view points per image pixel).
    private func displayedPictureSize() -> CGSize {
        let odd = quarterTurns % 2 == 1
        let lw = odd ? bounds.height : bounds.width, lh = odd ? bounds.width : bounds.height
        let s = min(lw / imageSize.width, lh / imageSize.height)
        let w = imageSize.width * s, h = imageSize.height * s
        return odd ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    /// View vector (from the view centre) to image fractions 0...1.
    private func imagePoint(_ p: NSPoint, clamped: Bool = true) -> CGPoint {
        let a = CGFloat(quarterTurns) * .pi / 2
        let vx = p.x - bounds.midX, vy = p.y - bounds.midY
        let lx = vx * cos(a) - vy * sin(a)
        let ly = vx * sin(a) + vy * cos(a)
        let odd = quarterTurns % 2 == 1
        let lw = odd ? bounds.height : bounds.width, lh = odd ? bounds.width : bounds.height
        let s = min(lw / imageSize.width, lh / imageSize.height)
        let f = CGPoint(x: lx / (imageSize.width * s) + 0.5, y: -ly / (imageSize.height * s) + 0.5)
        return clamped ? CGPoint(x: min(max(f.x, 0), 1), y: min(max(f.y, 0), 1)) : f
    }

    /// Image fractions to a point in the view.
    private func viewPoint(_ f: CGPoint) -> NSPoint {
        let odd = quarterTurns % 2 == 1
        let lw = odd ? bounds.height : bounds.width, lh = odd ? bounds.width : bounds.height
        let s = min(lw / imageSize.width, lh / imageSize.height)
        let lx = (f.x - 0.5) * imageSize.width * s
        let ly = -(f.y - 0.5) * imageSize.height * s
        let a = CGFloat(quarterTurns) * .pi / 2
        return NSPoint(x: bounds.midX + lx * cos(a) + ly * sin(a),
                       y: bounds.midY - lx * sin(a) + ly * cos(a))
    }

    /// Four corner brackets of a box centred on `c`, about the size of the area the magnifier would show.
    private func cornerPath(around c: NSPoint) -> CGPath {
        let pic = displayedPictureSize()
        let w = max(pic.width * boxFraction, 24), h = max(pic.height * boxFraction, 18)
        let arm = min(w, h) * 0.3
        let r = CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h)
        let path = CGMutablePath()
        for (corner, dx, dy) in [(CGPoint(x: r.minX, y: r.minY), 1.0, 1.0), (CGPoint(x: r.maxX, y: r.minY), -1.0, 1.0),
                                 (CGPoint(x: r.minX, y: r.maxY), 1.0, -1.0), (CGPoint(x: r.maxX, y: r.maxY), -1.0, -1.0)] {
            path.move(to: CGPoint(x: corner.x + dx * arm, y: corner.y))
            path.addLine(to: corner)
            path.addLine(to: CGPoint(x: corner.x, y: corner.y + dy * arm))
        }
        return path
    }

    /// The 4x5 frame in picture fractions (0...1, origin top-left): the same rectangle the sidecar records.
    private func cropRect() -> CGRect {
        let r = RawGeometry.fourByFive(in: CGRect(origin: .zero, size: imageSize), at: cropPosition)
        return CGRect(x: r.minX / imageSize.width, y: r.minY / imageSize.height,
                      width: r.width / imageSize.width, height: r.height / imageSize.height)
    }

    /// The 4x5 frame (long side along the picture's long side), in view points.
    private func cropPath() -> CGPath {
        let rect = cropRect()
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)].map(shownPoint)
        let path = CGMutablePath()
        path.addLines(between: corners)
        path.closeSubpath()
        return path
    }

    private func updateMarkers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        placedLayer.frame = bounds
        hoverLayer.frame = bounds
        cropLayer.frame = bounds
        cropLayer.path = showCropGuide && !magnified ? cropPath() : nil
        if magnified || !magnifierAvailable { placedLayer.path = nil; hoverLayer.path = nil }
        else {
            placedLayer.path = placed.map { cornerPath(around: viewPoint($0)) }
            hoverLayer.path = hover.map { cornerPath(around: $0) }
        }
        CATransaction.commit()
    }

    override func mouseMoved(with event: NSEvent) {
        guard !covered else { return }
        // Over something drawn on top of the picture (the status popup and its buttons): a normal pointer, no corners.
        if overlayUnderMouse(event) {
            if hover != nil { hover = nil; updateMarkers() }
            NSCursor.arrow.set()
            return
        }
        guard magnifierAvailable else { return }
        guard cropDrag == nil else { return }
        if !magnified { FrameView.invisibleCursor.set() }
        hover = convert(event.locationInWindow, from: nil)
        updateMarkers()
    }

    /// True when the window's hit test at the mouse finds a view other than this one, i.e. SwiftUI content on top.
    private func overlayUnderMouse(_ event: NSEvent) -> Bool {
        guard let content = window?.contentView else { return false }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        guard let hit = content.hitTest(point) else { return false }
        return hit !== self && !hit.isDescendant(of: self)
    }
    override func mouseDragged(with event: NSEvent) {
        if let last = cropDrag { moveCrop(from: last, to: pictureFraction(convert(event.locationInWindow, from: nil))); return }
        guard !magnifierAvailable else { mouseMoved(with: event); return }
        guard !covered, zoom > 1, let start = dragStart else { return }
        let p = convert(event.locationInWindow, from: nil)
        pan(by: NSPoint(x: p.x - start.x, y: p.y - start.y))
        dragStart = p
    }
    override func mouseUp(with event: NSEvent) {
        if cropDrag != nil { cropDrag = nil; window?.invalidateCursorRects(for: self) }
        if dragStart != nil { dragStart = nil; window?.invalidateCursorRects(for: self) }
    }
    override func mouseExited(with event: NSEvent) { hover = nil; updateMarkers() }

    override func mouseDown(with event: NSEvent) {
        guard !covered else { return }
        if event.modifierFlags.contains(.option) && showCropGuide && !magnified {
            if event.clickCount == 2 { setCropPosition(.centred); cropDrag = nil; return }
            cropDrag = pictureFraction(convert(event.locationInWindow, from: nil))
            hover = nil
            updateMarkers()
            NSCursor.closedHand.set()
            return
        }
        guard magnifierAvailable else {
            // Drag to pan; double-click returns to the whole picture.
            if event.clickCount == 2 { setZoom(1); return }
            dragStart = convert(event.locationInWindow, from: nil)
            if zoom > 1 { NSCursor.closedHand.set() }
            return
        }
        guard !magnified else { handleMagnifiedClick(event); return }
        let p = convert(event.locationInWindow, from: nil)
        let f = imagePoint(p)
        placed = f
        updateMarkers()
        onClick?(f)
        if event.clickCount == 2 { onDoubleClick?(f) }
    }

    /// Later clicks of a run are ignored, so the third click of a quick triple does not act on the new state.
    private func handleMagnifiedClick(_ event: NSEvent) {
        pendingMagnifiedClick?.cancel()
        pendingMagnifiedClick = nil
        switch event.clickCount {
        case 1:
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.magnified else { return }
                self.pendingMagnifiedClick = nil
                self.onMagnifiedClick?()
            }
            pendingMagnifiedClick = item
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: item)
        case 2:
            onMagnifiedDoubleClick?()
        default:
            break
        }
    }

    /// A view point to picture fractions (origin top-left), allowing for zoom and rotation. Not clamped, so a drag
    /// past the picture's edge still moves things.
    private func pictureFraction(_ p: NSPoint) -> CGPoint {
        let c = NSPoint(x: bounds.midX, y: bounds.midY), pos = zoom == 1 ? c : zoomedPosition()
        let q = NSPoint(x: c.x + (p.x - pos.x) / zoom, y: c.y + (p.y - pos.y) / zoom)
        return imagePoint(q, clamped: false)
    }

    /// Option-drag of the 4x5 frame: move it with the mouse, within the picture.
    private func moveCrop(from last: CGPoint, to now: CGPoint) {
        let r = cropRect()
        let slackX = 1 - r.width, slackY = 1 - r.height
        var p = cropPosition
        if slackX > 1e-6 { p.x += (now.x - last.x) / slackX }
        if slackY > 1e-6 { p.y += (now.y - last.y) / slackY }
        cropDrag = now
        setCropPosition(CropPosition(x: p.x, y: p.y))
    }

    private func setCropPosition(_ p: CropPosition) {
        guard p != cropPosition else { return }
        cropPosition = p
        onCropPositionChanged?(p)
    }

    override func layout() {
        super.layout()
        let b = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // For 90/270 the layer is laid out with width and height swapped, then turned,
        // so the rotated picture still fits the view.
        let odd = quarterTurns % 2 == 1
        imageLayer.bounds = CGRect(x: 0, y: 0, width: odd ? b.height : b.width, height: odd ? b.width : b.height)
        clampZoomCenter()
        imageLayer.position = zoom == 1 ? CGPoint(x: b.midX, y: b.midY) : zoomedPosition()
        imageLayer.transform = CATransform3DScale(CATransform3DMakeRotation(-CGFloat(quarterTurns) * .pi / 2, 0, 0, 1), zoom, zoom, 1)
        CATransaction.commit()
        updateMarkers()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Thread-safe. Called from the camera thread.
    func submit(jpeg: Data, arrivalNanos: UInt64) {
        lock.lock()
        if pending != nil { droppedFrames += 1 }
        pending = (jpeg, arrivalNanos)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { DispatchQueue.main.async { [weak self] in self?.drain() } }
    }

    /// Remember the full (un-magnified) picture's shape for click mapping.
    private func lastFullSize(_ img: CGImage) {
        guard !magnified else { return }
        let size = CGSize(width: img.width, height: img.height)
        if size != imageSize { imageSize = size; updateMarkers() }
    }

    private func drain() {
        lock.lock()
        let frame = pending
        pending = nil
        drainScheduled = false
        lock.unlock()
        guard let frame else { return }

        let t0 = DispatchTime.now().uptimeNanoseconds
        guard let src = CGImageSourceCreateWithData(frame.data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return }
        let t1 = DispatchTime.now().uptimeNanoseconds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = img
        CATransaction.commit()

        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if img.width > 0 { lastFullSize(img) }
        onDisplayed?(Double(now &- frame.arrival) / 1e6, Double(t1 - t0) / 1e6, CGSize(width: img.width, height: img.height))
    }
}
