// Keeping the shelf after a restart, and new screenshots.
import AppKit

// Saved as bookmarks, so a file that was renamed or moved is still found.
enum Saved {
    static let key = "places"

    static func write(_ places: [[URL]], to defaults: UserDefaults = .standard) {
        defaults.set(places.map { $0.compactMap { try? $0.bookmarkData() } }, forKey: key)
    }

    static func read(from defaults: UserDefaults = .standard) -> [[URL]] {
        (defaults.array(forKey: key) as? [[Data]] ?? []).map { $0.compactMap { data in
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale),
                  !url.pathComponents.contains(".Trash") else { return nil }
            return url
        } }
    }
}

// Tells which names are new in a folder. Only names are listed, nothing is opened.
final class FolderWatch {
    private let folder: URL
    private let found: ([URL]) -> Void
    private var source: DispatchSourceFileSystemObject?
    private var known: Set<String> = []

    init(_ folder: URL, found: @escaping ([URL]) -> Void) { self.folder = folder; self.found = found }
    deinit { source?.cancel() }

    // False when the folder cannot be read, for example when macOS did not allow it.
    func start() -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return false }
        known = Set(names)
        let handle = open(folder.path, O_EVTONLY)
        guard handle >= 0 else { return false }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: handle, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in self?.look() }
        source.setCancelHandler { close(handle) }
        source.resume()
        self.source = source
        return true
    }

    private func look() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        let fresh = names.filter { !known.contains($0) && !$0.hasPrefix(".") }.sorted()
        known = Set(names)
        if !fresh.isEmpty { found(fresh.map { folder.appendingPathComponent($0) }) }
    }
}

// New screenshots, from macOS itself and from CleanShot X. Off until switched on in the menu.
final class Screenshots {
    static var systemFolder: URL {
        let path = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location") ?? "~/Desktop"
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
    static var cleanShotFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CleanShot/media")
    }
    private let system: URL, cleanShot: URL, received: URL
    private let found: ([URL]) -> Void
    private var watches: [FolderWatch] = []

    init(system: URL = Screenshots.systemFolder, cleanShot: URL = Screenshots.cleanShotFolder, received: URL = Promised.folder, found: @escaping ([URL]) -> Void) {
        self.system = system; self.cleanShot = cleanShot; self.received = received; self.found = found
    }

    // True when at least one of the two folders can be watched.
    func start() -> Bool {
        let mac = FolderWatch(system) { [weak self] new in
            // macOS itself marks a screenshot, in any language, and that mark is what counts.
            let shots = new.filter { getxattr($0.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) > 0 }
            if !shots.isEmpty { self?.found(shots) }
        }
        let clean = FolderWatch(cleanShot) { [weak self] new in new.forEach { self?.waitForPicture(in: $0) } }
        watches = [mac, clean].filter { $0.start() }
        return !watches.isEmpty
    }

    // CleanShot makes a folder for each capture and writes the picture into it a moment later.
    // Shelfy keeps a copy, because CleanShot clears its own folder. Screen recordings are left out.
    private func waitForPicture(in folder: URL, lastSize: Int = -1, tries: Int = 20) {
        guard tries > 0 else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        let picture = files.first { ["png", "jpg", "jpeg", "heic", "webp"].contains($0.pathExtension.lowercased()) }
        let size = picture.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int } ?? 0
        guard let picture, size > 0, size == lastSize else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.waitForPicture(in: folder, lastSize: size, tries: tries - 1) }
            return
        }
        let own = received.appendingPathComponent(UUID().uuidString), copy = own.appendingPathComponent(picture.lastPathComponent)
        guard (try? FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)) != nil,
              (try? FileManager.default.copyItem(at: picture, to: copy)) != nil else { return }
        found([copy])
    }
}
