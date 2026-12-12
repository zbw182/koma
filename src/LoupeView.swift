// One photo filling the screen. Click or Z/space = 100% at that spot, drag = pan.
// The image is a CALayer with the decoded image as its contents: switching costs almost nothing.
import AppKit
import QuartzCore

final class LoupeView: NSView {
    weak var controller: Controller?
    /// ⌘Z on the photos undoes tags, stars and labels.
    override var undoManager: UndoManager? { controller?.cullUndo ?? super.undoManager }
    @objc func undo(_ sender: Any?) { controller?.cullUndo.undo() }
    @objc func redo(_ sender: Any?) { controller?.cullUndo.redo() }

    private let root = CALayer()
    private let imageLayer = CALayer()
    private let infoLayer = CATextLayer()
    private let badgeLayer = CALayer()
    private let checkLayer = CAShapeLayer()
    private let starsLayer = CATextLayer()
    private let labelLayer = CALayer()
    private let hintLayer = CATextLayer()
    private let barLayer = CALayer()
    private let exifLayer = CATextLayer()
    /// Focus peaking / clipping, a sublayer of the image so it turns and zooms with it.
    private let overlayLayer = CALayer()
    private var currentImage: CGImage?
    private var rawContents: Any?
    private var currentAdobeRGB = false
    private var gradedKey: String?
    private var gradedImage: CGImage?
    private var overlayKey: String?
    private static let overlayQueue = DispatchQueue(label: "com.zbw182.koma.overlay", qos: .userInitiated)
    private static let filmQueue = DispatchQueue(label: "com.zbw182.koma.film", qos: .userInitiated)
    private static let tokenLock = NSLock()
    private static var latestToken = 0
    private static var latestFilmToken = 0

    private(set) var photoID: Int?
    private var orientation = 1
    private var fullSize = CGSize.zero
    private(set) var zoomed = false
    private var zoomCenter = CGPoint(x: 0.5, y: 0.5)
    private var dragStart: CGPoint?
    private var dragMoved = false
    private var dragCenterStart = CGPoint.zero

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = root
        wantsLayer = true
        root.backgroundColor = Theme.washi.cgColor
        let noAnim: [String: CAAction] = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
                                          "transform": NSNull(), "hidden": NSNull(), "string": NSNull(),
                                          "frame": NSNull(), "path": NSNull(), "backgroundColor": NSNull()]
        for l in [imageLayer, barLayer, infoLayer, exifLayer, badgeLayer, checkLayer, starsLayer, labelLayer, hintLayer] as [CALayer] {
            l.actions = noAnim
            root.addSublayer(l)
        }
        overlayLayer.actions = noAnim
        overlayLayer.contentsGravity = .resize
        overlayLayer.magnificationFilter = .nearest
        overlayLayer.isHidden = true
        imageLayer.addSublayer(overlayLayer)
        exifLayer.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        exifLayer.fontSize = 12
        exifLayer.truncationMode = .end
        imageLayer.contentsGravity = .resize
        imageLayer.minificationFilter = .trilinear
        imageLayer.magnificationFilter = .linear

        for t in [infoLayer, starsLayer, hintLayer] {
            t.font = NSFont.systemFont(ofSize: 13, weight: .medium)
            t.fontSize = 13
            t.truncationMode = .middle
        }
        starsLayer.fontSize = 17
        starsLayer.alignmentMode = .right
        hintLayer.alignmentMode = .center

        badgeLayer.cornerRadius = 6
        badgeLayer.borderWidth = 2
        checkLayer.fillColor = nil
        checkLayer.lineWidth = 3.4
        checkLayer.lineCap = .round
        checkLayer.lineJoin = .round
        labelLayer.cornerRadius = 4
        applyTheme()
    }

    private var dark: Bool { controller?.pad.darkLoupe == true }
    /// On paper the photo sits like a print with a margin around it; on ink it fills the view.
    private var margin: CGFloat { dark ? 6 : 26 }

    /// Washi paper (the photo as a print) or sumi ink (View > Dark Loupe Background, B).
    func applyTheme() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let ink = dark ? Theme.washi : Theme.sumi
        root.backgroundColor = (dark ? Theme.inkMat : Theme.washi).cgColor
        barLayer.backgroundColor = (dark ? NSColor(white: 0, alpha: 0.6) : Theme.washi.withAlphaComponent(0.94)).cgColor
        barLayer.borderColor = Theme.hairline.cgColor
        barLayer.borderWidth = dark ? 0 : 1
        infoLayer.foregroundColor = ink.cgColor
        starsLayer.foregroundColor = ink.cgColor
        exifLayer.foregroundColor = (dark ? NSColor(white: 0.72, alpha: 1) : Theme.sumiSoft).cgColor
        hintLayer.foregroundColor = (dark ? NSColor(white: 0.7, alpha: 1) : Theme.sumiSoft).cgColor
        // a print on paper casts a soft shadow; on ink it does not need one
        imageLayer.shadowColor = NSColor.black.cgColor
        imageLayer.shadowOpacity = dark ? 0 : 0.22
        imageLayer.shadowRadius = 14
        imageLayer.shadowOffset = CGSize(width: 0, height: -4)
        CATransaction.commit()
        relayout()
        updateInfo()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let s = window?.backingScaleFactor ?? 2
        for l in [root, imageLayer, overlayLayer, barLayer, infoLayer, exifLayer, badgeLayer, checkLayer, starsLayer, labelLayer, hintLayer] as [CALayer] { l.contentsScale = s }
    }

    // MARK: tonen

    func clear() {
        photoID = nil
        imageLayer.contents = nil
        currentImage = nil
        rawContents = nil
        gradedKey = nil
        gradedImage = nil
        fullSize = .zero
        relayout()
        updateInfo()
        refreshOverlay()
    }

    /// Shows the best image available now. For the same photo, only a sharper one replaces it.
    func show(_ p: Photo, image: Decoded?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let samePhoto = photoID == p.id
        photoID = p.id
        orientation = p.orientation
        currentAdobeRGB = Export.isAdobeRGB(p)
        if let d = image {
            // an IOSurface (libjpeg-turbo) is shown without a copy; screenshots need the CGImage
            let raw: Any = (Snapshot.capturing ? nil : d.surface) ?? d.image
            rawContents = raw
            currentImage = d.image
            let filmOn = controller?.pad.filmSettings.isActive == true
            if !filmOn || !samePhoto || imageLayer.contents == nil {
                imageLayer.contents = raw
            }
            // thumbnails only know the aspect ratio; keep the last full size if it matches
            if d.isFull || d.fullSize.width >= 2000 || fullSize == .zero || !sameAspect(d.fullSize, fullSize) {
                fullSize = d.fullSize
            }
        } else if !samePhoto {
            imageLayer.contents = nil
            currentImage = nil
            rawContents = nil
            gradedKey = nil
            gradedImage = nil
        }
        CATransaction.commit()
        relayout()
        updateInfo()
        refreshFilm()
        refreshOverlay()
    }

    /// Applies the active FilmLook (LUT + grain + bloom) on the GPU for live Loupe preview (L).
    func refreshFilm() {
        guard let c = controller, let img = currentImage, let id = photoID else { return }
        let settings = c.pad.filmSettings
        guard settings.isActive else {
            Self.tokenLock.lock(); Self.latestFilmToken += 1; Self.tokenLock.unlock()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            imageLayer.contents = rawContents
            CATransaction.commit()
            return
        }
        let key = "\(id)-\(img.width)-\(settings.cacheKey)"
        if key == gradedKey, let cached = gradedImage {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            imageLayer.contents = cached
            CATransaction.commit()
            return
        }
        Self.tokenLock.lock(); Self.latestFilmToken += 1; let token = Self.latestFilmToken; Self.tokenLock.unlock()
        let adobe = currentAdobeRGB
        Self.filmQueue.async { [weak self] in
            let stale = { Self.tokenLock.lock(); defer { Self.tokenLock.unlock() }; return Self.latestFilmToken != token }
            if stale() { return }
            guard let graded = FilmLook.apply(to: img, settings: settings, adobeRGB: adobe) else { return }
            DispatchQueue.main.async {
                guard let self = self, !stale(), self.photoID == id else { return }
                self.gradedKey = key
                self.gradedImage = graded
                CATransaction.begin(); CATransaction.setDisableActions(true)
                self.imageLayer.contents = graded
                CATransaction.commit()
            }
        }
    }

    /// Focus peaking and clipping for the image on screen, computed in the background (newest request wins).
    func refreshOverlay() {
        guard let c = controller, let img = currentImage, let id = photoID, c.pad.focusPeaking || c.pad.showClipping else {
            overlayKey = nil
            Self.tokenLock.lock(); Self.latestToken += 1; Self.tokenLock.unlock()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            overlayLayer.contents = nil
            overlayLayer.isHidden = true
            CATransaction.commit()
            return
        }
        let peaking = c.pad.focusPeaking, clipping = c.pad.showClipping
        let maxEdge = zoomed ? 4096 : 2400
        let key = "\(id)-\(img.width)-\(maxEdge)-\(peaking)-\(clipping)"
        if key == overlayKey { return }
        if overlayKey?.hasPrefix("\(id)-") != true {
            // another photo: never show the previous photo's overlay on this one
            CATransaction.begin(); CATransaction.setDisableActions(true)
            overlayLayer.contents = nil
            CATransaction.commit()
        }
        overlayKey = key
        Self.tokenLock.lock(); Self.latestToken += 1; let token = Self.latestToken; Self.tokenLock.unlock()
        let stale: () -> Bool = { Self.tokenLock.lock(); defer { Self.tokenLock.unlock() }; return Self.latestToken != token }
        Self.overlayQueue.async { [weak self] in
            if stale() { return }
            let out = Overlays.make(img, peaking: peaking, clipping: clipping, maxEdge: maxEdge, stale: stale)
            DispatchQueue.main.async {
                guard let self = self, !stale() else { return }
                CATransaction.begin(); CATransaction.setDisableActions(true)
                self.overlayLayer.contents = out
                self.overlayLayer.isHidden = out == nil
                CATransaction.commit()
            }
        }
    }

    private func sameAspect(_ a: CGSize, _ b: CGSize) -> Bool {
        guard a.height > 0, b.height > 0 else { return false }
        return abs(a.width / a.height - b.width / b.height) < 0.01
    }

    private var displayedPixelSize: CGSize {
        Orientation.swapsAxes(orientation) ? CGSize(width: fullSize.height, height: fullSize.width) : fullSize
    }

    private var barHeight: CGFloat { controller?.pad.showInfo == true ? 58 : 38 }

    /// The area a fit-size photo sits in: above the HUD bar on washi paper so the print never overlaps it.
    private var fitArea: CGRect {
        if dark { return bounds.insetBy(dx: margin, dy: margin) }
        let bottom = barHeight + 16
        let h = max(20, bounds.height - bottom - margin)
        return CGRect(x: bounds.minX + margin, y: bounds.minY + bottom, width: max(20, bounds.width - margin * 2), height: h)
    }

    private var pointsPerPixel: CGFloat {
        if zoomed { return 1 / (window?.backingScaleFactor ?? 2) }
        let d = displayedPixelSize
        guard d.width > 0, d.height > 0 else { return 1 }
        let avail = fitArea
        return min(avail.width / d.width, avail.height / d.height)
    }

    /// Where the image sits in fit view (for clicks).
    private var fitRect: CGRect {
        let d = displayedPixelSize
        guard d.width > 0 else { return .zero }
        let avail = fitArea
        let s = min(avail.width / d.width, avail.height / d.height)
        let w = d.width * s, h = d.height * s
        return CGRect(x: avail.midX - w / 2, y: avail.midY - h / 2, width: w, height: h)
    }

    func relayout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let b = bounds
        layoutOverlay()
        guard fullSize.width > 0, imageLayer.contents != nil else {
            imageLayer.isHidden = true
            return
        }
        imageLayer.isHidden = false
        let s = pointsPerPixel
        let d = displayedPixelSize
        let dw = d.width * s, dh = d.height * s
        let swap = Orientation.swapsAxes(orientation)
        imageLayer.setAffineTransform(.identity)
        imageLayer.bounds = CGRect(x: 0, y: 0, width: swap ? dh : dw, height: swap ? dw : dh)
        imageLayer.shadowPath = CGPath(rect: imageLayer.bounds, transform: nil)
        overlayLayer.frame = imageLayer.bounds
        let avail = fitArea
        var pos = CGPoint(x: avail.midX, y: avail.midY)
        if zoomed {
            pos.x = b.midX + (0.5 - zoomCenter.x) * dw
            pos.y = b.midY + (0.5 - zoomCenter.y) * dh
            pos.x = dw > b.width ? min(max(pos.x, b.maxX - dw / 2), b.minX + dw / 2) : b.midX
            pos.y = dh > b.height ? min(max(pos.y, b.maxY - dh / 2), b.minY + dh / 2) : b.midY
            zoomCenter = CGPoint(x: 0.5 - (pos.x - b.midX) / dw, y: 0.5 - (pos.y - b.midY) / dh)
        }
        imageLayer.position = pos
        imageLayer.setAffineTransform(CGAffineTransform(rotationAngle: Orientation.angle(orientation)))
    }

    override func layout() {
        super.layout()
        relayout()
    }

    private func layoutOverlay() {
        let b = bounds
        let infoOn = controller?.pad.showInfo == true
        barLayer.frame = CGRect(x: 0, y: 0, width: b.width, height: infoOn ? 58 : 38)
        infoLayer.frame = CGRect(x: 14, y: 10, width: max(0, b.width - 200), height: 20)
        exifLayer.frame = CGRect(x: 14, y: 34, width: max(0, b.width - 28), height: 18)
        exifLayer.isHidden = !infoOn
        badgeLayer.frame = CGRect(x: b.maxX - 50, y: b.maxY - 50, width: 36, height: 36)
        checkLayer.frame = badgeLayer.frame
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 9, y: 18))
        path.addLine(to: CGPoint(x: 15, y: 11))
        path.addLine(to: CGPoint(x: 27, y: 25))
        checkLayer.path = path
        starsLayer.frame = CGRect(x: b.maxX - 230, y: 8, width: 200, height: 24)
        labelLayer.frame = CGRect(x: b.maxX - 26, y: 12, width: 14, height: 14)
        hintLayer.frame = CGRect(x: 0, y: b.midY - 10, width: b.width, height: 22)
    }

    func updateInfo() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let c = controller, let p = c.session.currentPhoto, p.id == photoID else {
            infoLayer.string = ""
            starsLayer.string = ""
            badgeLayer.isHidden = true
            checkLayer.isHidden = true
            labelLayer.isHidden = true
            hintLayer.string = controller?.session.visible.isEmpty == false ? "" : "No photo"
            exifLayer.string = ""
            return
        }
        hintLayer.string = imageLayer.contents == nil ? "Loading..." : ""
        exifLayer.string = c.pad.showInfo ? (c.cameraSummary(for: p) ?? "") : ""
        let when = ExifDate.displayFormatter.string(from: p.captureDate)
        var info = "\(c.session.currentIndex + 1) / \(c.session.visible.count)     \(p.name)     \(when)"
        if zoomed { info += "     100%" }
        if c.pad.filmSettings.isActive {
            let fs = c.pad.filmSettings
            let tag = fs.preset == .custom && !fs.customCubePath.isEmpty
                ? ((fs.customCubePath as NSString).lastPathComponent as NSString).deletingPathExtension
                : (fs.preset == .none ? "Film" : fs.preset.label)
            info += "     \(tag)"
        }
        if let ppl = p.people, !ppl.isEmpty { info += "     " + ppl.map { Codes.expand($0) }.joined(separator: ", ") }
        infoLayer.string = info
        starsLayer.string = p.rating > 0 ? String(repeating: "★", count: p.rating) : ""
        badgeLayer.isHidden = false
        // tagged: a solid hanko in the ink colour with a tick in the paper colour
        let ink = dark ? Theme.washi : Theme.sumi, paper = dark ? Theme.inkMat : Theme.washi
        badgeLayer.backgroundColor = p.tagged ? ink.cgColor : paper.withAlphaComponent(0.5).cgColor
        badgeLayer.borderColor = p.tagged ? ink.cgColor : ink.withAlphaComponent(0.45).cgColor
        checkLayer.strokeColor = paper.cgColor
        checkLayer.isHidden = !p.tagged
        if let l = p.label {
            labelLayer.isHidden = false
            labelLayer.backgroundColor = l.color.cgColor
            starsLayer.frame.origin.x = bounds.maxX - 240
        } else {
            labelLayer.isHidden = true
            starsLayer.frame.origin.x = bounds.maxX - 220
        }
    }

    // MARK: zoom

    func setZoom(_ on: Bool, at viewPoint: CGPoint?) {
        guard on != zoomed else { return }
        if on {
            let fr = fitRect
            let pt = viewPoint ?? CGPoint(x: bounds.midX, y: bounds.midY)
            var u = CGPoint(x: 0.5, y: 0.5)
            if fr.width > 0, fr.contains(pt) {
                u = CGPoint(x: (pt.x - fr.minX) / fr.width, y: (pt.y - fr.minY) / fr.height)
            }
            zoomed = true
            let d = displayedPixelSize
            let s = pointsPerPixel
            let dw = d.width * s, dh = d.height * s
            if dw > 0, dh > 0 {
                zoomCenter = CGPoint(x: u.x - (pt.x - bounds.midX) / dw, y: u.y - (pt.y - bounds.midY) / dh)
            }
        } else {
            zoomed = false
        }
        relayout()
        updateInfo()
        refreshOverlay()
        controller?.zoomChanged()
    }

    func mouseLocationInView() -> CGPoint? {
        guard let w = window else { return nil }
        let p = convert(w.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(p) ? p : nil
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(e.locationInWindow, from: nil)
        if e.clickCount == 2 && !zoomed {
            controller?.setMode(.grid)
            return
        }
        dragStart = p
        dragMoved = false
        dragCenterStart = zoomCenter
        if !zoomed { setZoom(true, at: p) ; dragCenterStart = zoomCenter; dragMoved = true }
    }

    override func mouseDragged(with e: NSEvent) {
        guard zoomed, let start = dragStart else { return }
        let p = convert(e.locationInWindow, from: nil)
        let d = displayedPixelSize
        let s = pointsPerPixel
        let dw = d.width * s, dh = d.height * s
        guard dw > 0, dh > 0 else { return }
        if abs(p.x - start.x) + abs(p.y - start.y) > 3 { dragMoved = true }
        zoomCenter = CGPoint(x: dragCenterStart.x - (p.x - start.x) / dw, y: dragCenterStart.y - (p.y - start.y) / dh)
        relayout()
    }

    override func mouseUp(with e: NSEvent) {
        defer { dragStart = nil }
        guard dragStart != nil else { return }
        if zoomed && !dragMoved { setZoom(false, at: nil) }
    }

    override func scrollWheel(with e: NSEvent) {
        guard zoomed else { return super.scrollWheel(with: e) }
        let d = displayedPixelSize
        let s = pointsPerPixel
        let dw = d.width * s, dh = d.height * s
        guard dw > 0, dh > 0 else { return }
        zoomCenter.x -= e.scrollingDeltaX / dw
        zoomCenter.y += e.scrollingDeltaY / dh
        relayout()
    }

    override func keyDown(with e: NSEvent) {
        guard let c = controller else { return super.keyDown(with: e) }
        let mods = e.modifierFlags.intersection([.command, .option, .control])
        if mods.isEmpty {
            switch e.keyCode {
            case 123, 126: c.move(-1); return
            case 124, 125: c.move(1); return
            case 115: c.setCurrent(0); return
            case 119: c.setCurrent(c.session.visible.count - 1); return
            case 36, 76:
                if zoomed { setZoom(false, at: nil) } else { c.setMode(.grid) }
                return
            case 53:
                if zoomed { setZoom(false, at: nil) } else { c.setMode(.grid) }
                return
            case 49:
                setZoom(!zoomed, at: mouseLocationInView())
                return
            default: break
            }
            if e.charactersIgnoringModifiers?.lowercased() == "z" {
                setZoom(!zoomed, at: mouseLocationInView())
                return
            }
        }
        if c.handleCommonKey(e) { return }
        super.keyDown(with: e)
    }

    /// For the self test: the geometry as it is on screen now.
    var debugGeometry: (bounds: CGRect, position: CGPoint, transform: CGAffineTransform, contents: Bool) {
        (imageLayer.bounds, imageLayer.position, imageLayer.affineTransform(), imageLayer.contents != nil)
    }
}

extension LoupeView: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool { controller?.validateCullMenu(item) ?? true }
}
