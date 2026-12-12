// Culling aids (camera info, focus peaking, clipping), the simple side panel and a reversible Move to Trash.
import AppKit
import UniformTypeIdentifiers

extension Controller: NSMenuItemValidation {
    // MARK: camera info (I), focus peaking (F), clipping (J)

    /// The camera settings line for a photo; nil while it is read in the background (the views update when it is in).
    func cameraSummary(for p: Photo) -> String? {
        let key = p.url.path
        if let s = cameraInfoCache[key] { return s.isEmpty ? nil : s }
        guard !cameraInfoLoading.contains(key) else { return nil }
        cameraInfoLoading.insert(key)
        let url = p.url
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let s = CameraInfo.summary(url) ?? ""
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.cameraInfoLoading.remove(key)
                if self.cameraInfoCache.count > 20_000 { self.cameraInfoCache.removeAll() }
                self.cameraInfoCache[key] = s
                guard !s.isEmpty else { return }
                if self.session.mode == .loupe, self.session.currentPhoto?.url.path == key { self.main.loupe.updateInfo() }
                if self.session.mode == .compare { self.main.compare.updateInfo() }
            }
        }
        return nil
    }

    func toggleInfo() {
        pad.showInfo.toggle()
        main.loupe.relayout()
        main.loupe.updateInfo()
        if session.mode == .compare { main.compare.updateInfo() }
    }

    func toggleFocusPeaking() {
        pad.focusPeaking.toggle()
        main.loupe.refreshOverlay()
        if session.mode != .loupe { session.message = pad.focusPeaking ? "Focus peaking is on: open a photo (↩) to see the sharp edges in green." : "Focus peaking is off." }
    }

    func toggleClipping() {
        pad.showClipping.toggle()
        main.loupe.refreshOverlay()
        if session.mode != .loupe { session.message = pad.showClipping ? "Clipping is on: open a photo (↩) to see clipped highlights in red and crushed shadows in blue." : "Clipping is off." }
    }

    @objc func menuToggleInfo(_ sender: Any?) { toggleInfo() }
    @objc func menuToggleFocusPeaking(_ sender: Any?) { toggleFocusPeaking() }
    @objc func menuToggleClipping(_ sender: Any?) { toggleClipping() }
    @objc func menuToggleDarkLoupe(_ sender: Any?) { toggleDarkLoupe() }
    @objc func menuToggleFilmLook(_ sender: Any?) { toggleFilmLook() }

    func toggleDarkLoupe() {
        pad.darkLoupe.toggle()
        main.loupe.applyTheme()
        main.compare.applyTheme()
    }

    /// L: toggle Film Look preview on/off (switches between Off and the last active look, defaulting to 90s Cinema).
    func toggleFilmLook() {
        if pad.filmPreset == FilmPreset.none.rawValue {
            let next = pad.filmLastPreset
            if next == FilmPreset.custom.rawValue && pad.filmCubePath.isEmpty {
                pad.filmPreset = FilmPreset.cinema90s.rawValue
            } else {
                pad.filmPreset = next
            }
        } else {
            pad.filmPreset = FilmPreset.none.rawValue
        }
        filmSettingsChanged()
        if session.mode != .loupe {
            let s = pad.filmSettings
            session.message = s.isActive
                ? "Film look on (\(s.preset.label)): open a photo (↩) to preview, or export as Camera JPEG."
                : "Film look off."
        }
    }

    func filmSettingsChanged() {
        main.loupe.refreshFilm()
        main.loupe.updateInfo()
    }

    func chooseCubeLUT() {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowedContentTypes = [UTType(filenameExtension: "cube")].compactMap { $0 }
        p.prompt = "Load"
        p.message = "Choose a 3D LUT file (.cube) for Loupe preview and Camera JPEG export."
        p.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK, let u = p.url, let self = self else { return }
            guard let lut = FilmLook.loadCube(path: u.path) else {
                self.session.message = "Could not read 3D LUT from \(u.lastPathComponent)."
                return
            }
            self.pad.filmCubePath = u.path
            self.pad.filmPreset = FilmPreset.custom.rawValue
            self.filmSettingsChanged()
            self.session.message = "Loaded \(lut.dimension)³ LUT: \(u.lastPathComponent)."
        }
    }
    @objc func menuToggleSimplePanel(_ sender: Any?) { pad.simplePanel.toggle() }
    @objc func menuMoveToTrash(_ sender: Any?) { moveToTrash() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(menuToggleInfo(_:)): item.state = pad.showInfo ? .on : .off
        case #selector(menuToggleFocusPeaking(_:)): item.state = pad.focusPeaking ? .on : .off
        case #selector(menuToggleClipping(_:)): item.state = pad.showClipping ? .on : .off
        case #selector(menuToggleDarkLoupe(_:)): item.state = pad.darkLoupe ? .on : .off
        case #selector(menuToggleFilmLook(_:)): item.state = pad.filmSettings.isActive ? .on : .off
        case #selector(menuToggleSimplePanel(_:)): item.state = pad.simplePanel ? .on : .off
        case #selector(menuAutoAdvance(_:)): item.state = autoAdvance ? .on : .off
        case #selector(menuMoveToTrash(_:)):
            // ⌘⌫ in a text field deletes to the start of the line, as always
            if window.firstResponder is NSText { return false }
            return !cullTargets.isEmpty && session.busy == nil
        default: break
        }
        return true
    }

    // MARK: Move to Trash (⌘⌫), undoable with ⌘Z

    typealias TrashedPhoto = (photo: Photo, files: [(from: URL, to: URL)])

    /// The photo you are on (or the selection in the grid) to the Trash, with its JPG twin and XMP. Never deletes.
    func moveToTrash() {
        guard session.busy == nil, !opening else { return }
        let targets = cullTargets
        guard !targets.isEmpty else { return }
        if session.readOnly {
            session.message = session.onCard || session.lockedVolume
                ? "Koma never changes a memory card. Ingest it first, then move photos to the Trash."
                : "This folder is set as read-only, so Koma does not move anything out of it."
            return
        }
        trash(targets)
    }

    private func trash(_ targets: [Photo]) {
        writer.flush(wait: true)
        let fm = FileManager.default
        var moved: [TrashedPhoto] = []
        var failed: [String] = []
        for p in targets {
            var files: [(from: URL, to: URL)] = []
            var ok = true
            for u in p.allFiles where fm.fileExists(atPath: u.path) {
                var out: NSURL?
                do {
                    try fm.trashItem(at: u, resultingItemURL: &out)
                    if let o = out as URL? { files.append((u, o)) }
                } catch {
                    ok = false
                    failed.append("\(u.lastPathComponent): \(error.localizedDescription)")
                    break
                }
            }
            if ok {
                moved.append((p, files))
            } else {
                for f in files.reversed() { try? fm.moveItem(at: f.to, to: f.from) }   // all or nothing per photo
            }
        }
        guard !moved.isEmpty else {
            session.message = "Could not move to the Trash: \(failed.prefix(2).joined(separator: "; "))"
            return
        }
        if session.mode == .compare { leaveCompare(toLoupe: false) }
        session.remove(moved.map { $0.photo })
        if session.visible.isEmpty && session.mode != .grid { setMode(.grid) }
        refreshAll()
        main.loupe.updateInfo()
        cullUndo.beginUndoGrouping()
        cullUndo.registerUndo(withTarget: self) { c in c.restoreFromTrash(moved) }
        cullUndo.setActionName("Move to Trash")
        cullUndo.endUndoGrouping()
        let n = moved.count
        var msg = "Moved \(n) photo\(n == 1 ? "" : "s") to the Trash. ⌘Z puts \(n == 1 ? "it" : "them") back."
        if !failed.isEmpty { msg += " Not moved: \(failed.prefix(2).joined(separator: "; "))" }
        session.message = msg
    }

    private func restoreFromTrash(_ items: [TrashedPhoto]) {
        let fm = FileManager.default
        var restored: [Photo] = []
        var failed: [String] = []
        for item in items {
            var ok = true
            for f in item.files {
                do { try fm.moveItem(at: f.to, to: f.from) } catch { ok = false; failed.append(f.from.lastPathComponent) }
            }
            if ok { restored.append(item.photo) }
        }
        for p in restored { session.insertSorted(p) }
        session.recount()
        if let first = restored.first, let i = session.visible.firstIndex(where: { $0 === first }) { setCurrent(i) }
        refreshAll()
        main.loupe.updateInfo()
        cullUndo.beginUndoGrouping()
        cullUndo.registerUndo(withTarget: self) { c in c.trash(restored) }
        cullUndo.setActionName("Move to Trash")
        cullUndo.endUndoGrouping()
        session.message = failed.isEmpty
            ? "Put \(restored.count) photo\(restored.count == 1 ? "" : "s") back from the Trash."
            : "Put \(restored.count) back; not found in the Trash: \(failed.prefix(3).joined(separator: ", "))"
    }
}
