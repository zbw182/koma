// Two to four photos side by side, to pick the best of a burst. Zoom and pan are linked: space or a click shows
// every photo at 100% on the same spot, and dragging moves them together. Keys work on the active photo (white frame).
import AppKit

final class CompareView: NSView {
    weak var controller: Controller?
    /// ⌘Z on the photos undoes tags, stars and labels.
    override var undoManager: UndoManager? { controller?.cullUndo ?? super.undoManager }
    @objc func undo(_ sender: Any?) { controller?.cullUndo.undo() }
    @objc func redo(_ sender: Any?) { controller?.cullUndo.redo() }

    private final class Pane {
        let clip = CALayer()        // the pane: clips its photo when zoomed in
        let image = CALayer()
        let frame = CAShapeLayer()  // white frame: the active photo
        let info = CATextLayer()
        var photo: Photo?
        var fullSize = CGSize.zero
        var orientation = 1
        var rect = CGRect.zero
    }

    private var panes: [Pane] = []
    private(set) var photos: [Photo] = []
    private(set) var active = 0
    /// Continuous linked zoom multiplier relative to Fit (1.0 = Fit, > 1.0 = zoomed in up to 400% native pixels).
    private(set) var zoomFactor: CGFloat = 1.0
    var zoomed: Bool { zoomFactor > 1.001 }
    /// The same spot in every photo, as a fraction of the image (0.5, 0.5 is the middle).
    private var zoomCenter = CGPoint(x: 0.5, y: 0.5)
    private let zoomBar = ZoomControlBar()
    private var dragStart: CGPoint?
    private var dragCenterStart = CGPoint.zero
    private var dragMoved = false
    private let noAnim: [String: CAAction] = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
                                              "transform": NSNull(), "hidden": NSNull(), "string": NSNull(), "path": NSNull()]

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.washi.cgColor
        zoomBar.onZoomOut = { [weak self] in self?.zoomOut(at: nil) }
        zoomBar.onZoomIn = { [weak self] in self?.zoomIn(at: nil) }
        zoomBar.onResetOr100 = { [weak self] in
            guard let self = self else { return }
            self.setZoom(!self.zoomed, at: nil)
        }
        addSubview(zoomBar)
    }

    /// Paper or ink, as the loupe (B).
    func applyTheme() {
        let dark = controller?.pad.darkLoupe == true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = (dark ? Theme.inkMat : Theme.washi).cgColor
        for pane in panes { style(pane) }
        CATransaction.commit()
        zoomBar.applyTheme(dark: dark)
    }

    private func style(_ pane: Pane) {
        let dark = controller?.pad.darkLoupe == true
        let ink = dark ? Theme.washi : Theme.sumi
        pane.clip.backgroundColor = (dark ? Theme.inkMat : Theme.washi).cgColor
        pane.frame.fillColor = ink.cgColor
        pane.frame.strokeColor = nil
        pane.info.foregroundColor = ink.cgColor
        pane.info.backgroundColor = (dark ? NSColor(white: 0, alpha: 0.55) : Theme.washi.withAlphaComponent(0.9)).cgColor
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var activePhoto: Photo? { photos.indices.contains(active) ? photos[active] : nil }

    /// Shows these photos, at fit size, with one of them active.
    func show(_ ps: [Photo], active a: Int) {
        photos = ps
        active = max(0, min(ps.count - 1, a))
        zoomFactor = 1.0
        zoomCenter = CGPoint(x: 0.5, y: 0.5)
        panes.forEach { $0.clip.removeFromSuperlayer() }
        panes = ps.map { p in
            let pane = Pane()
            pane.photo = p
            pane.orientation = p.orientation
            pane.clip.masksToBounds = true
            pane.clip.actions = noAnim
            pane.image.actions = noAnim
            pane.frame.actions = noAnim
            pane.info.actions = noAnim
            pane.info.fontSize = 12
            pane.info.truncationMode = .end
            pane.info.cornerRadius = 4
            style(pane)
            pane.info.contentsScale = window?.backingScaleFactor ?? 2
            pane.clip.addSublayer(pane.image)
            pane.clip.addSublayer(pane.info)
            pane.clip.addSublayer(pane.frame)
            if let zLayer = zoomBar.layer {
                layer?.insertSublayer(pane.clip, below: zLayer)
            } else {
                layer?.addSublayer(pane.clip)
            }
            return pane
        }
        refresh()
    }

    func setActive(_ i: Int) {
        guard !photos.isEmpty else { return }
        active = max(0, min(photos.count - 1, i))
        relayout()
    }

    /// The best image there is for each photo: 100% when zoomed, else the screen image, the stand-in or the thumbnail.
    func refresh() {
        guard let c = controller else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for pane in panes {
            guard let p = pane.photo else { continue }
            let full = zoomed ? c.pipeline.full(p.id) : nil
            if let d = full ?? c.pipeline.screen(p.id) ?? c.pipeline.preview(p.id) ?? c.pipeline.thumb(p.id) {
                pane.image.contents = (Snapshot.capturing ? nil : d.surface) ?? d.image
                if d.isFull || d.fullSize.width >= 2000 || pane.fullSize == .zero { pane.fullSize = d.fullSize }
            }
        }
        CATransaction.commit()
        updateInfo()
    }

    /// A new image for one photo is ready.
    func refresh(id: Int) {
        if panes.contains(where: { $0.photo?.id == id }) { refresh() }
    }

    /// 2 side by side, 3 or 4 in two rows.
    private func paneRects() -> [CGRect] {
        let b = bounds, n = panes.count, gap: CGFloat = 4
        guard n > 0 else { return [] }
        if n <= 2 {
            let w = (b.width - gap * CGFloat(n - 1)) / CGFloat(n)
            return (0..<n).map { CGRect(x: b.minX + CGFloat($0) * (w + gap), y: b.minY, width: w, height: b.height) }
        }
        let w = (b.width - gap) / 2, h = (b.height - gap) / 2
        return (0..<n).map { i in
            let col = i % 2, row = i / 2
            return CGRect(x: b.minX + CGFloat(col) * (w + gap), y: b.maxY - CGFloat(row + 1) * h - CGFloat(row) * gap, width: w, height: h)
        }
    }

    private func displayed(_ pane: Pane) -> CGSize {
        Orientation.swapsAxes(pane.orientation) ? CGSize(width: pane.fullSize.height, height: pane.fullSize.width) : pane.fullSize
    }

    private func fitScale(_ pane: Pane) -> CGFloat {
        let d = displayed(pane)
        guard d.width > 0, d.height > 0 else { return 1 }
        let avail = CGRect(origin: .zero, size: pane.rect.size).insetBy(dx: 4, dy: 4)
        return min(avail.width / d.width, avail.height / d.height)
    }

    private var pixel100Scale: CGFloat { 1 / (window?.backingScaleFactor ?? 2) }

    private var activePane: Pane? { panes.indices.contains(active) ? panes[active] : panes.first }

    private var factorFor100Percent: CGFloat {
        guard let pane = activePane else { return 2.0 }
        let fs = fitScale(pane)
        guard fs > 0 else { return 2.0 }
        return max(1.5, pixel100Scale / fs)
    }

    private var maxZoomFactor: CGFloat { max(8.0, factorFor100Percent * 4.0) }

    var zoomPercent: Int {
        guard let pane = activePane, pane.fullSize.width > 0 else { return 100 }
        return max(1, Int((scale(pane) / pixel100Scale * 100).rounded()))
    }

    private func scale(_ pane: Pane) -> CGFloat { fitScale(pane) * zoomFactor }

    func relayout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for (i, (pane, r)) in zip(panes, paneRects()).enumerated() {
            pane.rect = r
            pane.clip.frame = r
            let local = CGRect(origin: .zero, size: r.size)
            pane.frame.path = i == active && panes.count > 1
                ? Theme.bracketPath(in: local.insetBy(dx: 5, dy: 5), arm: min(40, local.width * 0.12), thickness: 4, flipped: false) : nil
            layoutInfo(pane, in: local)
            guard pane.fullSize.width > 0, pane.image.contents != nil else { pane.image.isHidden = true; continue }
            pane.image.isHidden = false
            let s = scale(pane), d = displayed(pane)
            let dw = d.width * s, dh = d.height * s
            let swap = Orientation.swapsAxes(pane.orientation)
            pane.image.setAffineTransform(.identity)
            pane.image.bounds = CGRect(x: 0, y: 0, width: swap ? dh : dw, height: swap ? dw : dh)
            var pos = CGPoint(x: local.midX, y: local.midY)
            if zoomed {
                pos.x = local.midX + (0.5 - zoomCenter.x) * dw
                pos.y = local.midY + (0.5 - zoomCenter.y) * dh
                pos.x = dw > local.width ? min(max(pos.x, local.maxX - dw / 2), local.minX + dw / 2) : local.midX
                pos.y = dh > local.height ? min(max(pos.y, local.maxY - dh / 2), local.minY + dh / 2) : local.midY
            }
            pane.image.position = pos
            pane.image.setAffineTransform(CGAffineTransform(rotationAngle: Orientation.angle(pane.orientation)))
        }
        let zSize = zoomBar.intrinsicContentSize
        zoomBar.frame = CGRect(x: bounds.maxX - zSize.width - 14, y: 14, width: zSize.width, height: zSize.height)
        zoomBar.isHidden = panes.isEmpty
        zoomBar.update(label: zoomed ? "\(zoomPercent)%" : "Fit", canZoomOut: zoomed, canZoomIn: zoomFactor < maxZoomFactor - 0.02)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SS"
        return f
    }()

    /// Name, time to the hundredth (bursts), tag, stars and label at the top of each photo.
    private func layoutInfo(_ pane: Pane, in local: CGRect) {
        let text = (pane.info.string as? String) ?? ""
        let w = min(local.width - 16, CGFloat(text.count) * 7.2 + 8)
        pane.info.frame = CGRect(x: 8, y: local.maxY - 28, width: w, height: 19)
        pane.info.isHidden = text.isEmpty
    }

    /// The texts above the photos (after a tag, stars or a label).
    func updateInfo() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for pane in panes {
            guard let p = pane.photo else { continue }
            var parts: [String] = []
            if p.tagged { parts.append("✓ Tagged") }
            if p.rating > 0 { parts.append(String(repeating: "★", count: p.rating)) }
            if let l = p.label { parts.append(l.englishName) }
            CompareView.timeFormatter.timeZone = p.captureZone ?? .current
            parts.append(p.name)
            parts.append(CompareView.timeFormatter.string(from: p.captureDate))
            if controller?.pad.showInfo == true, let s = controller?.cameraSummary(for: p) { parts.append(s) }
            pane.info.string = "  " + parts.joined(separator: "   ") + "  "
        }
        CATransaction.commit()
        relayout()
    }

    // MARK: zoom, pan, keys

    private func paneIndex(at p: CGPoint) -> Int? { panes.firstIndex { $0.rect.contains(p) } }

    private var zoomStops: [CGFloat] {
        let f100 = factorFor100Percent
        let raw: [CGFloat] = [0.25, 0.35, 0.50, 0.75, 1.0, 1.5, 2.0, 3.0, 4.0].map { $0 * f100 }
        var stops: [CGFloat] = [1.0]
        for s in raw where s > 1.08 && s <= maxZoomFactor + 0.01 {
            if let last = stops.last, s / last < 1.15 { continue }
            stops.append(s)
        }
        if let last = stops.last, maxZoomFactor / last > 1.18 { stops.append(maxZoomFactor) }
        return stops
    }

    func zoomIn(at viewPoint: CGPoint? = nil) {
        let next = zoomStops.first(where: { $0 > zoomFactor * 1.06 }) ?? min(maxZoomFactor, zoomFactor * 1.35)
        setZoomFactor(next, at: viewPoint ?? mouseInView())
    }

    func zoomOut(at viewPoint: CGPoint? = nil) {
        guard zoomed else { return }
        let prev = zoomStops.last(where: { $0 < zoomFactor / 1.06 }) ?? 1.0
        setZoomFactor(prev, at: viewPoint ?? mouseInView())
    }

    func setZoomFactor(_ target: CGFloat, at viewPoint: CGPoint?) {
        let clamped: CGFloat = target <= 1.015 ? 1.0 : min(maxZoomFactor, target)
        guard abs(clamped - zoomFactor) > 0.0005 else { return }
        let wasZoomed = zoomed
        if let pt = viewPoint, let i = paneIndex(at: pt) {
            let pane = panes[i]
            let s = scale(pane), d = displayed(pane)
            let dw = d.width * s, dh = d.height * s
            if dw > 0, dh > 0 {
                let local = CGPoint(x: pt.x - pane.rect.minX, y: pt.y - pane.rect.minY)
                let midX = pane.rect.width / 2, midY = pane.rect.height / 2
                var oldX = midX, oldY = midY
                if wasZoomed {
                    oldX = midX + (0.5 - zoomCenter.x) * dw
                    oldY = midY + (0.5 - zoomCenter.y) * dh
                    oldX = dw > pane.rect.width ? min(max(oldX, pane.rect.width - dw / 2), dw / 2) : midX
                    oldY = dh > pane.rect.height ? min(max(oldY, pane.rect.height - dh / 2), dh / 2) : midY
                }
                let u = CGPoint(
                    x: min(1, max(0, (local.x - (oldX - dw / 2)) / dw)),
                    y: min(1, max(0, (local.y - (oldY - dh / 2)) / dh))
                )
                zoomFactor = clamped
                if zoomed {
                    let ns = scale(pane), ndw = d.width * ns, ndh = d.height * ns
                    if ndw > 0, ndh > 0 {
                        zoomCenter = CGPoint(
                            x: min(1, max(0, u.x - (local.x - midX) / ndw)),
                            y: min(1, max(0, u.y - (local.y - midY) / ndh))
                        )
                    }
                } else {
                    zoomCenter = CGPoint(x: 0.5, y: 0.5)
                }
            } else {
                zoomFactor = clamped
            }
        } else {
            zoomFactor = clamped
            if !zoomed { zoomCenter = CGPoint(x: 0.5, y: 0.5) }
        }
        if wasZoomed != zoomed {
            refresh()
            controller?.zoomChanged()
        } else {
            relayout()
        }
    }

    func setZoom(_ on: Bool, at viewPoint: CGPoint?) {
        setZoomFactor(on ? factorFor100Percent : 1.0, at: viewPoint)
    }

    override func magnify(with e: NSEvent) {
        guard !panes.isEmpty else { return }
        let pt = convert(e.locationInWindow, from: nil)
        let mult = max(0.5, min(2.0, 1.0 + e.magnification))
        setZoomFactor(zoomFactor * mult, at: pt)
    }

    override func smartMagnify(with e: NSEvent) {
        guard !panes.isEmpty else { return }
        let pt = convert(e.locationInWindow, from: nil)
        setZoom(!zoomed, at: pt)
    }

    private func mouseInView() -> CGPoint? {
        guard let w = window else { return nil }
        let p = convert(w.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(p) ? p : nil
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(e.locationInWindow, from: nil)
        if let i = paneIndex(at: p), i != active { setActive(i) }
        if e.clickCount == 2 && !zoomed { controller?.leaveCompare(toLoupe: true); return }
        dragStart = p
        dragMoved = false
        dragCenterStart = zoomCenter
        if !zoomed { setZoom(true, at: p); dragCenterStart = zoomCenter; dragMoved = true }
    }

    override func mouseDragged(with e: NSEvent) {
        guard zoomed, let start = dragStart, let pane = panes.indices.contains(active) ? panes[active] : nil else { return }
        let p = convert(e.locationInWindow, from: nil)
        let s = scale(pane), d = displayed(pane)
        let dw = d.width * s, dh = d.height * s
        guard dw > 0, dh > 0 else { return }
        if abs(p.x - start.x) + abs(p.y - start.y) > 4 { dragMoved = true }
        zoomCenter = CGPoint(x: min(1, max(0, dragCenterStart.x - (p.x - start.x) / dw)),
                             y: min(1, max(0, dragCenterStart.y - (p.y - start.y) / dh)))
        relayout()
    }

    override func mouseUp(with e: NSEvent) {
        defer { dragStart = nil }
        guard dragStart != nil else { return }
        if zoomed && !dragMoved { setZoom(false, at: nil) }
    }

    override func scrollWheel(with e: NSEvent) {
        let mods = e.modifierFlags.intersection([.command, .option])
        if !mods.isEmpty, !panes.isEmpty {
            let pt = convert(e.locationInWindow, from: nil)
            let delta = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 0.012 : e.scrollingDeltaY * 0.12
            if abs(delta) > 0.0005 { setZoomFactor(zoomFactor * exp(delta), at: pt) }
            return
        }
        guard zoomed, let pane = panes.indices.contains(active) ? panes[active] : nil else { return super.scrollWheel(with: e) }
        let s = scale(pane), d = displayed(pane)
        let dw = d.width * s, dh = d.height * s
        guard dw > 0, dh > 0 else { return }
        zoomCenter.x = min(1, max(0, zoomCenter.x - e.scrollingDeltaX / dw))
        zoomCenter.y = min(1, max(0, zoomCenter.y + e.scrollingDeltaY / dh))
        relayout()
    }

    override func keyDown(with e: NSEvent) {
        guard let c = controller else { return super.keyDown(with: e) }
        let mods = e.modifierFlags.intersection([.command, .option, .control])
        if mods.isEmpty {
            switch e.keyCode {
            case 123, 126: setActive(active - 1); return          // ← ↑: the previous photo becomes active
            case 124, 125: setActive(active + 1); return          // → ↓: the next one
            case 36, 76: c.leaveCompare(toLoupe: true); return     // return: this photo in the loupe
            case 53:
                if zoomed { setZoom(false, at: nil) } else { c.leaveCompare(toLoupe: false) }
                return
            case 49: setZoom(!zoomed, at: mouseInView()); return
            default: break
            }
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "z": setZoom(!zoomed, at: mouseInView()); return
            case "+", "=": zoomIn(at: mouseInView()); return
            case "-", "_": zoomOut(at: mouseInView()); return
            case "c": c.leaveCompare(toLoupe: false); return
            default: break
            }
        }
        if c.handleCommonKey(e) { return }
        super.keyDown(with: e)
    }
}

extension CompareView: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool { controller?.validateCullMenu(item) ?? true }
}
