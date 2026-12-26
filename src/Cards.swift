// Memory cards: Koma notices a card going in (a disk with DCIM or Sony cinema/M4ROOT folders that is
// removable media or formatted like a card), lists it at the top of the panel, checked, and you choose:
// look at it on the card, ingest photos, or run Slate Media Ingest (photos + video organized by camera/format/fps).
import AppKit

struct Card: Identifiable, Equatable {
    /// The volume, for example /Volumes/EOS_DIGITAL or /Volumes/A004CBLC.
    let url: URL
    let name: String
    /// Photos as Koma counts them (a CR3/ARW with its JPG twin is one); nil while counting.
    var photos: Int?
    /// Video clips detected (Sony CINE .mxf or M4ROOT .MP4/.MXF); nil while counting.
    var videos: Int?
    /// Space in use on the card.
    let usedBytes: Int64
    let locked: Bool
    var checked = true

    var id: String { url.path }
}

final class CardWatcher: ObservableObject {
    @Published private(set) var cards: [Card] = []
    /// Fired on main thread when a memory card is freshly mounted while Koma is running.
    var onCardInserted: ((URL) -> Void)?
    private var observers: [NSObjectProtocol] = []
    /// File access on a card can be slow (a reader waking up), so it never runs on the main thread.
    private let queue = DispatchQueue(label: "com.zbw182.koma.cards", qos: .utility)

    static let keys: Set<URLResourceKey> = [.volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsLocalKey, .volumeIsReadOnlyKey,
                                            .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeTypeNameKey]

    var checked: [Card] { cards.filter { $0.checked } }

    /// Whether a volume has Sony camera markers (*_CINE, M4ROOT, PRIVATE/M4ROOT, SONY, PRIVATE/SONY, or DCIM/*MSDCF).
    /// Returns true on EPERM as well so the UI can surface a clear permission/read error instead of silently hiding the card.
    static func hasSonyMarkers(_ volume: URL) -> Bool {
        let fm = FileManager.default
        let names: [String]
        do {
            names = try fm.contentsOfDirectory(atPath: volume.path)
        } catch {
            let nsErr = error as NSError
            if nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSFileReadNoPermissionError { return true }
            if nsErr.domain == NSPOSIXErrorDomain && (nsErr.code == Int(EPERM) || nsErr.code == Int(EIO)) { return true }
            return false
        }
        let set = Set(names)
        if set.contains("SONY") || set.contains("M4ROOT") { return true }
        if names.contains(where: { $0.hasSuffix("_CINE") }) { return true }
        if set.contains("PRIVATE"), let priv = try? fm.contentsOfDirectory(atPath: volume.appendingPathComponent("PRIVATE").path) {
            let pset = Set(priv)
            if pset.contains("SONY") || pset.contains("M4ROOT") { return true }
        }
        if set.contains("DCIM"), let dcim = try? fm.contentsOfDirectory(atPath: volume.appendingPathComponent("DCIM").path) {
            if dcim.contains(where: { $0.uppercased().contains("MSDCF") }) { return true }
        }
        return false
    }

    /// A memory card: a local disk with DCIM or Sony cinema/video folders that is removable media (an SD card,
    /// also in a built-in slot), or an external disk formatted like a card (exFAT or FAT, as cameras do).
    /// Not an SSD with a copy of a card on it, and never a network drive.
    static func isCard(_ volume: URL) -> Bool {
        guard let v = try? volume.resourceValues(forKeys: keys), v.volumeIsLocal != false else { return false }
        let fs = (v.volumeTypeName ?? "").lowercased()
        let fat = fs.contains("exfat") || fs.contains("msdos") || fs.contains("fat")
        guard v.volumeIsRemovable == true || (v.volumeIsInternal != true && fat) else { return false }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: volume.appendingPathComponent("DCIM").path, isDirectory: &isDir), isDir.boolValue {
            return true
        }
        return hasSonyMarkers(volume)
    }

    /// The card a folder or file is on (nil when it is not on a memory card).
    static func cardVolume(of url: URL) -> URL? {
        guard let volume = (try? url.resourceValues(forKeys: [.volumeURLKey]))?.volume, isCard(volume) else { return nil }
        return volume
    }

    /// Whether a folder (a card, or a folder on it such as DCIM/100EOSR5) is on a memory card.
    static func isOnCard(_ folder: URL) -> Bool {
        guard let volume = (try? folder.resourceValues(forKeys: [.volumeURLKey]))?.volume else { return false }
        return isCard(volume)
    }

    func start() {
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] n in
            if let u = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
                self?.check(u, newlyMounted: true)
            }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] n in
            if let u = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { self?.remove(u) }
        })
        // cards that were already in when Koma started
        queue.async { [weak self] in
            let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(CardWatcher.keys),
                                                                options: [.skipHiddenVolumes]) ?? []
            DispatchQueue.main.async { volumes.forEach { self?.check($0, newlyMounted: false) } }
        }
    }

    func setChecked(_ id: String, _ on: Bool) {
        guard let i = cards.firstIndex(where: { $0.id == id }) else { return }
        cards[i].checked = on
    }

    private static func countSonyVideos(on volume: URL) -> Int {
        let fm = FileManager.default
        var count = 0
        if let top = try? fm.contentsOfDirectory(at: volume, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for dir in top where dir.lastPathComponent.hasSuffix("_CINE") {
                let clipDir = dir.appendingPathComponent("Clip")
                if let subdirs = try? fm.contentsOfDirectory(at: clipDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    count += subdirs.count
                }
            }
        }
        for rel in ["M4ROOT/CLIP", "PRIVATE/M4ROOT/CLIP"] {
            let clipDir = volume.appendingPathComponent(rel)
            if let files = try? fm.contentsOfDirectory(at: clipDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                count += files.filter { ["MP4", "MXF", "MOV"].contains($0.pathExtension.uppercased()) }.count
            }
        }
        return count
    }

    /// A volume appeared: if it is a card, list it (checked) and count its photos/videos in the background.
    func check(_ volume: URL, newlyMounted: Bool = false) {
        let url = volume.standardizedFileURL
        guard !cards.contains(where: { $0.url == url }) else { return }
        queue.async { [weak self] in
            guard CardWatcher.isCard(url) else { return }
            let v = try? url.resourceValues(forKeys: CardWatcher.keys)
            let used = Int64(max(0, (v?.volumeTotalCapacity ?? 0) - (v?.volumeAvailableCapacity ?? 0)))
            let card = Card(url: url, name: v?.volumeName ?? url.lastPathComponent, photos: nil, videos: nil, usedBytes: used,
                            locked: v?.volumeIsReadOnly ?? false)
            DispatchQueue.main.async {
                guard let self = self, !self.cards.contains(where: { $0.url == url }) else { return }
                self.cards.append(card)
                if newlyMounted {
                    self.onCardInserted?(url)
                }
            }
            let dcim = url.appendingPathComponent("DCIM")
            let nPhotos = FileManager.default.fileExists(atPath: dcim.path)
                ? Scanner.group(Scanner.collectFiles([dcim])).count
                : 0
            let nVideos = CardWatcher.countSonyVideos(on: url)
            DispatchQueue.main.async {
                guard let self = self, let i = self.cards.firstIndex(where: { $0.url == url }) else { return }
                self.cards[i].photos = nPhotos
                self.cards[i].videos = nVideos
                if nPhotos == 0 && nVideos == 0 { self.cards[i].checked = false }
            }
        }
    }

    func remove(_ volume: URL) {
        let url = volume.standardizedFileURL
        cards.removeAll { $0.url == url }
    }
}
