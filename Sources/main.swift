// Shelfy: a small drag-and-drop file shelf for the Mac.
// It opens under its menu bar icon. Drop files on any place; files dropped on the same place become one stack.
// Drag a stack out and all its files go together, or click it to open it and take one file.
// No network, no clipboard access, no analytics. Original files are never moved or changed.
import AppKit
import QuickLookThumbnailing
import QuickLookUI
import ServiceManagement

// MARK: - The files on the shelf

final class ShelfStore {
    static let columns = 3, mostPlaces = 15
    private(set) var places: [[URL]] = Array(repeating: [], count: columns)
    private(set) var lastCleared: [[URL]] = []
    var onChange: () -> Void = {}
    var isEmpty: Bool { places.allSatisfy(\.isEmpty) }
    var firstFree: Int { places.firstIndex(where: \.isEmpty) ?? places.count - 1 }

    func add(_ urls: [URL], to place: Int) {
        guard places.indices.contains(place) else { return add(urls, to: firstFree) }
        var seen = Set(places[place].map { $0.standardizedFileURL.path })
        let fresh = urls.filter { FileManager.default.fileExists(atPath: $0.path) && seen.insert($0.standardizedFileURL.path).inserted }
        guard !fresh.isEmpty else { return }
        places[place] += fresh
        settle()
    }

    // A whole stack dropped on another place: moves there, or joins the stack that is there.
    func move(from: Int, to: Int) {
        guard from != to, places.indices.contains(from), places.indices.contains(to) else { return }
        let files = places[from]
        places[from] = []
        let known = Set(places[to].map(\.path))
        places[to] += files.filter { !known.contains($0.path) }
        settle()
    }

    func remove(_ url: URL, from place: Int) {
        guard places.indices.contains(place), places[place].contains(url) else { return }
        lastCleared = [[url]]
        places[place].removeAll { $0 == url }
        settle()
    }

    // Files kept from the last time the app ran.
    func load(_ saved: [[URL]]) { places = saved; settle() }

    func clear(_ place: Int) {
        guard places.indices.contains(place), !places[place].isEmpty else { return }
        lastCleared = [places[place]]
        places[place] = []
        settle()
    }

    func clearAll() {
        guard !isEmpty else { return }
        lastCleared = places.filter { !$0.isEmpty }
        places = []
        settle()
    }

    func restore() { let back = lastCleared; lastCleared = []; back.forEach { add($0, to: firstFree) } }

    // A file can be deleted or renamed while it waits on the shelf.
    func dropMissing() {
        let alive = places.map { $0.filter { FileManager.default.fileExists(atPath: $0.path) } }
        if alive != places { places = alive; settle() }
    }

    // Full rows, and always at least one free place. A stack never changes its place by itself.
    private func settle() {
        let used = (places.lastIndex { !$0.isEmpty } ?? -1) + 1
        let hasGap = places.prefix(used).contains(where: \.isEmpty)
        let rows = max(1, (used + (hasGap ? 0 : 1) + Self.columns - 1) / Self.columns)
        let count = min(rows * Self.columns, Self.mostPlaces)
        places = Array(places.prefix(count)) + Array(repeating: [], count: max(0, count - places.count))
        onChange()
    }
}

// MARK: - Files that apps create only when dropped (Mail attachments, some browsers)

enum Promised {
    static let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Shelf/Received")
    static let queue: OperationQueue = { let q = OperationQueue(); q.qualityOfService = .userInitiated; return q }()

    static func newFolder() -> URL? {
        let url = folder.appendingPathComponent(UUID().uuidString)
        return (try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)) == nil ? nil : url
    }

    // Only ever deletes inside Shelf's own cache folder.
    static func removeOld(days: Double = 7, keep: [URL] = [], in folder: URL = folder) {
        let kept = Set(keep.map { $0.deletingLastPathComponent().standardizedFileURL.path })
        let old = Date().addingTimeInterval(-days * 86_400)
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for item in items where !kept.contains(item.standardizedFileURL.path) {
            if let date = try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, date < old {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }
}

// MARK: - The shelf itself

final class ShelfView: NSView, NSDraggingSource, QLPreviewPanelDataSource {
    static let smallCell = NSSize(width: 108, height: 116), gap: CGFloat = 8, edge: CGFloat = 10, footer: CGFloat = 26
    // Five sizes. The chosen one is remembered, and shrinks only while the shelf would not fit on the screen.
    static let zooms: [CGFloat] = [1, 1.25, 1.55, 1.9, 2.3]
    static var zoom: Int {
        get { min(max(UserDefaults.standard.integer(forKey: "zoom"), 0), zooms.count - 1) }
        set { UserDefaults.standard.set(min(max(newValue, 0), zooms.count - 1), forKey: "zoom") }
    }
    private(set) static var factor: CGFloat = 1
    static var cell: NSSize { NSSize(width: (smallCell.width * factor).rounded(), height: (smallCell.height * factor).rounded()) }
    let store: ShelfStore
    private var thumbnails: [URL: NSImage] = [:]
    private var target: Int? { didSet { if target != oldValue { needsDisplay = true } } }
    private var pressed: (point: NSPoint, place: Int)?
    private var dragged: Int?
    private var draggedFile: URL?
    private var selected: Int?
    private var previewed: [URL] = []
    var onResize: () -> Void = {}
    // An open stack shows each of its files in a cell of its own.
    private(set) var open: Int?
    private(set) var page = 0
    var cells: [[URL]] {
        guard let open, store.places.indices.contains(open) else { return store.places }
        return store.places[open].dropFirst(page * ShelfStore.mostPlaces).prefix(ShelfStore.mostPlaces).map { [$0] }
    }
    var wantedSize: NSSize { Self.size(places: max(cells.count, ShelfStore.columns)) }
    let smaller = NSButton(), bigger = NSButton()
    private let back = NSButton(), earlier = NSButton(), later = NSButton()
    private var droppedInside = false
    private var closeButtons: [NSButton] = []
    let removeAll = NSButton()
    private var asking = false
    private var askTimer: Timer?

    init(store: ShelfStore) {
        self.store = store
        super.init(frame: NSRect(origin: .zero, size: Self.size(places: store.places.count)))
        registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        setAccessibilityLabel("File shelf")
        removeAll.isBordered = false
        removeAll.target = self
        removeAll.action = #selector(removeAllClicked)
        addSubview(removeAll)
        for (button, symbol, label, action) in [(back, "chevron.left", "Back to all places", #selector(closeStack)), (earlier, "chevron.left.circle", "Earlier files", #selector(turnBack)), (later, "chevron.right.circle", "More files", #selector(turnOn)),
                                                (smaller, "minus.magnifyingglass", "Smaller", #selector(zoomOut)), (bigger, "plus.magnifyingglass", "Bigger", #selector(zoomIn))] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.isBordered = false; button.toolTip = label; button.target = self; button.action = action; button.isHidden = true
            addSubview(button)
        }
        back.title = "Back"; back.imagePosition = .imageLeading; back.font = .systemFont(ofSize: 11, weight: .medium)
        styleRemoveAll()
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }

    // Places
    static func size(places: Int) -> NSSize {
        let columns = CGFloat(ShelfStore.columns), rows = CGFloat((places + ShelfStore.columns - 1) / ShelfStore.columns)
        return NSSize(width: edge * 2 + columns * cell.width + (columns - 1) * gap, height: edge * 2 + rows * cell.height + (rows - 1) * gap + footer)
    }
    func frame(of place: Int) -> NSRect {
        let column = CGFloat(place % ShelfStore.columns), row = CGFloat(place / ShelfStore.columns)
        return NSRect(x: Self.edge + column * (Self.cell.width + Self.gap), y: Self.edge + row * (Self.cell.height + Self.gap), width: Self.cell.width, height: Self.cell.height)
    }
    // Zoom
    @objc func zoomIn() { setZoom(Self.zoom + 1) }
    @objc func zoomOut() { setZoom(Self.zoom - 1) }
    func setZoom(_ step: Int) { Self.zoom = step; onResize(); styleRemoveAll() }
    func useZoom(in area: NSSize) {
        let columns = CGFloat(ShelfStore.columns), rows = CGFloat((max(cells.count, ShelfStore.columns) + ShelfStore.columns - 1) / ShelfStore.columns)
        let wide = (area.width - 16 - Self.edge * 2 - (columns - 1) * Self.gap) / (columns * Self.smallCell.width)
        let high = (area.height - 14 - Self.edge * 2 - (rows - 1) * Self.gap - Self.footer) / (rows * Self.smallCell.height)
        let factor = max(0.6, min(Self.zooms[Self.zoom], wide, high))
        guard factor != Self.factor else { return }
        Self.factor = factor
        thumbnails = [:] // drawn again in the new size
        refresh()
    }

    // The nearest place, so a drop between two places is never lost.
    func place(at point: NSPoint) -> Int {
        cells.indices.min { a, b in
            let p = frame(of: a), q = frame(of: b)
            return hypot(p.midX - point.x, p.midY - point.y) < hypot(q.midX - point.x, q.midY - point.y)
        } ?? 0
    }

    func refresh() {
        if let place = open, !store.places.indices.contains(place) || store.places[place].count < 2 { open = nil }
        page = open.map { min(page, (store.places[$0].count - 1) / ShelfStore.mostPlaces) } ?? 0
        if let cell = selected, !cells.indices.contains(cell) || cells[cell].isEmpty { selected = nil }
        let factor = Self.factor
        for url in cells.flatMap({ $0.suffix(3) }) where thumbnails[url] == nil {
            thumbnails[url] = NSWorkspace.shared.icon(forFile: url.path)
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 72 * Self.factor, height: 72 * Self.factor), scale: 2, representationTypes: .thumbnail)
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] result, _ in
                guard let image = result?.nsImage else { return }
                DispatchQueue.main.async {
                    // A picture made for the size before is not kept.
                    guard let self, self.thumbnails[url] != nil, factor == Self.factor else { return }
                    self.thumbnails[url] = image; self.needsDisplay = true
                }
            }
        }
        let all = Set(store.places.joined())
        thumbnails = thumbnails.filter { all.contains($0.key) }
        closeButtons.forEach { $0.removeFromSuperview() }
        removeAllToolTips()
        closeButtons = cells.indices.filter { !cells[$0].isEmpty }.map { place in
            let area = frame(of: place), button = NSButton()
            button.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove from the shelf")
            button.isBordered = false; button.contentTintColor = .secondaryLabelColor; button.toolTip = "Remove from the shelf"
            button.tag = place; button.target = self; button.action = #selector(clearPlace(_:))
            button.frame = NSRect(x: area.minX + 4, y: area.minY + 4, width: 18, height: 18)
            addSubview(button)
            addToolTip(NSRect(x: area.minX, y: area.minY + 24, width: area.width, height: area.height - 24), owner: self, userData: nil)
            return button
        }
        stopAsking()
    }
    @objc private func clearPlace(_ sender: NSButton) {
        guard cells.indices.contains(sender.tag) else { return }
        if let open, let url = cells[sender.tag].first { store.remove(url, from: open) } else { store.clear(sender.tag) }
    }

    // Opening a stack
    func openStack(_ place: Int) {
        guard open == nil, store.places.indices.contains(place), store.places[place].count > 1 else { return }
        open = place; page = 0; changeOfView()
    }
    @objc func closeStack() { open = nil; changeOfView() }
    @objc private func turnBack() { page = max(0, page - 1); changeOfView() }
    @objc func turnOn() { page += 1; changeOfView() }
    private func changeOfView() { selected = nil; target = nil; refresh(); onResize() }
    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        let cell = place(at: point)
        return cells.indices.contains(cell) ? cells[cell].map(\.lastPathComponent).joined(separator: "\n") : ""
    }

    // Remove All: the first click asks, a second click within four seconds removes.
    @objc func removeAllClicked() {
        askTimer?.invalidate()
        if asking { asking = false; store.clearAll(); styleRemoveAll(); return }
        asking = true
        styleRemoveAll()
        askTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in self?.stopAsking() }
    }
    func stopAsking() { askTimer?.invalidate(); asking = false; styleRemoveAll() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); styleRemoveAll() }
    private func styleRemoveAll() {
        let title = asking ? "Click again to remove all" : "Remove All"
        removeAll.isHidden = store.isEmpty || open != nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            removeAll.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: asking ? .semibold : .medium), .foregroundColor: asking ? NSColor.systemRed : NSColor.labelColor.withAlphaComponent(0.72)])
        }
        removeAll.sizeToFit()
        removeAll.setFrameOrigin(NSPoint(x: bounds.width - removeAll.frame.width - Self.edge - 2, y: bounds.height - Self.footer + 7 - removeAll.frame.height / 2))
        let middle = bounds.height - Self.footer + 7, files = open.map { store.places.indices.contains($0) ? store.places[$0].count : 0 } ?? 0
        back.isHidden = open == nil
        earlier.isHidden = files <= ShelfStore.mostPlaces; later.isHidden = earlier.isHidden
        earlier.isEnabled = page > 0; later.isEnabled = (page + 1) * ShelfStore.mostPlaces < files
        back.sizeToFit()
        back.setFrameOrigin(NSPoint(x: Self.edge, y: middle - back.frame.height / 2))
        later.frame = NSRect(x: bounds.width - Self.edge - 22, y: middle - 10, width: 20, height: 20)
        earlier.frame = later.frame.offsetBy(dx: -24, dy: 0)
        smaller.frame = NSRect(x: bounds.midX - 22, y: middle - 10, width: 20, height: 20)
        bigger.frame = smaller.frame.offsetBy(dx: 24, dy: 0)
        smaller.isEnabled = Self.zoom > 0; bigger.isEnabled = Self.zoom < Self.zooms.count - 1
        // The question needs the room at the smallest sizes.
        smaller.isHidden = asking && removeAll.frame.minX < bigger.frame.maxX + 4; bigger.isHidden = smaller.isHidden
        needsDisplay = true
    }

    // Drawing
    override func draw(_ dirty: NSRect) {
        if open != nil, target != nil {
            let all = NSBezierPath(roundedRect: NSRect(x: 5, y: 5, width: bounds.width - 10, height: bounds.height - Self.footer - 8), xRadius: 15, yRadius: 15)
            NSColor.controlAccentColor.withAlphaComponent(0.14).setFill(); all.fill()
            NSColor.controlAccentColor.setStroke(); all.lineWidth = 2; all.stroke()
        }
        for (place, files) in cells.enumerated() {
            let area = frame(of: place), isTarget = open == nil && target == place
            let box = NSBezierPath(roundedRect: area.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12)
            if isTarget {
                NSColor.controlAccentColor.withAlphaComponent(0.18).setFill(); box.fill()
                NSColor.controlAccentColor.setStroke(); box.lineWidth = 2; box.stroke()
            } else if files.isEmpty {
                box.setLineDash([5, 5], count: 2, phase: 0); box.lineWidth = 1.25
                NSColor.labelColor.withAlphaComponent(0.28).setStroke(); box.stroke()
            } else {
                NSColor.labelColor.withAlphaComponent(0.07).setFill(); box.fill()
                if selected == place { NSColor.controlAccentColor.setStroke(); box.lineWidth = 2; box.stroke() }
            }
            if files.isEmpty { drawFree(in: area) } else { drawStack(files, in: area) }
        }
        let total = open.map { store.places[$0].count } ?? store.places.joined().count
        var line = total == 0 ? "Drop files on any place" : total == 1 ? "1 file" : "\(total) files"
        if open != nil, total > ShelfStore.mostPlaces { line = "\(page * ShelfStore.mostPlaces + 1)–\(page * ShelfStore.mostPlaces + cells.count) of \(total)" }
        (line as NSString).draw(at: NSPoint(x: open == nil ? Self.edge + 4 : back.frame.maxX + 10, y: bounds.height - Self.footer), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor.withAlphaComponent(0.72)])
    }

    private static var textSize: CGFloat { min(11 * max(factor, 0.9), 15).rounded() }

    private func drawFree(in area: NSRect) {
        guard let icon = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 20 * Self.factor, weight: .regular).applying(.init(hierarchicalColor: .secondaryLabelColor))) else { return }
        icon.draw(in: NSRect(x: area.midX - icon.size.width / 2, y: area.minY + 42 * Self.factor - icon.size.height / 2, width: icon.size.width, height: icon.size.height),
                  from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        text("Drop here", in: area, y: 78 * Self.factor, size: Self.textSize, weight: .medium, color: .labelColor.withAlphaComponent(0.72))
    }

    private func drawStack(_ files: [URL], in area: NSRect) {
        let top = Array(files.suffix(3))
        for (index, url) in top.enumerated() {
            draw(thumbnails[url], center: NSPoint(x: area.midX, y: area.minY + 48 * Self.factor), angle: [0, -8, 8][top.count - 1 - index])
        }
        text(files.count == 1 ? files[0].lastPathComponent : "\(files.count) files", in: area, y: 92 * Self.factor, size: Self.textSize, weight: .semibold, color: .labelColor)
    }

    private func draw(_ image: NSImage?, center: NSPoint, angle: CGFloat) {
        guard let image, image.size.width > 0, image.size.height > 0 else { return }
        let scale = min(64 * Self.factor / image.size.width, 64 * Self.factor / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        NSGraphicsContext.saveGraphicsState()
        let move = NSAffineTransform()
        move.translateX(by: center.x, yBy: center.y); move.rotate(byDegrees: angle); move.concat()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28); shadow.shadowBlurRadius = 4; shadow.shadowOffset = NSSize(width: 0, height: -1.5); shadow.set()
        image.draw(in: NSRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
    }

    private func text(_ string: String, in area: NSRect, y: CGFloat, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
        let style = NSMutableParagraphStyle(); style.alignment = .center; style.lineBreakMode = .byTruncatingMiddle
        (string as NSString).draw(in: NSRect(x: area.minX + 6, y: area.minY + y, width: area.width - 12, height: size + 5),
                                  withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: style])
    }

    // Dropping in
    private func isOwn(_ info: NSDraggingInfo) -> Bool { (info.draggingSource as? ShelfView) === self }
    private func aim(_ info: NSDraggingInfo) -> NSDragOperation {
        let place = place(at: convert(info.draggingLocation, from: nil))
        if open != nil, isOwn(info) { target = nil; return [] } // a file of the open stack is already here
        if isOwn(info) {
            target = place == dragged ? nil : place
            return place == dragged ? [] : .generic
        }
        target = place
        return .copy
    }
    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation { aim(info) }
    override func draggingUpdated(_ info: NSDraggingInfo) -> NSDragOperation { aim(info) }
    override func draggingExited(_ info: NSDraggingInfo?) { target = nil }
    override func draggingEnded(_ info: NSDraggingInfo) { target = nil }
    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        let place = place(at: convert(info.draggingLocation, from: nil))
        target = nil
        guard isOwn(info) else { return take(from: info.draggingPasteboard, to: open ?? place) }
        guard open == nil, let from = dragged, from != place else { return false }
        droppedInside = true
        store.move(from: from, to: place)
        return true
    }

    @discardableResult func take(from board: NSPasteboard, to place: Int) -> Bool {
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            store.add(urls, to: place)
            return true
        }
        guard let promises = board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
              !promises.isEmpty, let folder = Promised.newFolder() else { return false }
        for promise in promises {
            promise.receivePromisedFiles(atDestination: folder, operationQueue: Promised.queue) { [store] url, error in
                guard error == nil else { return }
                DispatchQueue.main.async { store.add([url], to: place) }
            }
        }
        return true
    }

    // Dragging out: the whole stack of one place, or one file of an open stack
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pressed = (point, place(at: point))
    }
    // A press without a drag is a click: it opens a stack, or marks a single file.
    override func mouseUp(with event: NSEvent) {
        guard let place = pressed?.place else { return }
        pressed = nil
        click(place, at: convert(event.locationInWindow, from: nil))
    }
    func click(_ place: Int, at point: NSPoint) {
        guard cells.indices.contains(place), frame(of: place).contains(point), !cells[place].isEmpty else { selected = nil; needsDisplay = true; return }
        if cells[place].count > 1 { openStack(place) } else { selected = place; needsDisplay = true }
    }
    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let start = pressed, hypot(point.x - start.point.x, point.y - start.point.y) > 4 else { return }
        pressed = nil
        store.dropMissing()
        guard cells.indices.contains(start.place), !cells[start.place].isEmpty else { return }
        startDrag(start.place)
        beginDraggingSession(with: dragItems(of: start.place), event: event, source: self)
    }

    func dragItems(of place: Int) -> [NSDraggingItem] {
        let area = frame(of: place)
        return cells[place].map { url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(NSRect(x: area.midX - 28, y: area.minY + 20, width: 56, height: 56), contents: thumbnails[url] ?? NSWorkspace.shared.icon(forFile: url.path))
            return item
        }
    }

    // Copy only, so no app can move or delete the original file.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .generic : .copy
    }
    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) { finishDrag(accepted: !operation.isEmpty) }
    func finishDrag(accepted: Bool) {
        if accepted, !droppedInside, let place = dragged {
            if let draggedFile, let open { store.remove(draggedFile, from: open) } else { store.clear(place) }
        }
        dragged = nil; draggedFile = nil; droppedInside = false
    }
    func startDrag(_ place: Int) { dragged = place; draggedFile = open == nil ? nil : cells[place].first; droppedInside = false }

    // Preview: the space bar shows the files under the mouse, or the marked one.
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49:
            let mouse = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) } ?? .zero
            preview(cells.indices.first { frame(of: $0).contains(mouse) && !cells[$0].isEmpty } ?? selected)
        case 24, 69: zoomIn() // + =
        case 27, 78: zoomOut() // -
        case 53: if open != nil { closeStack() } else { window?.orderOut(nil) }
        default: super.keyDown(with: event)
        }
    }
    func preview(_ place: Int?) {
        guard let place, cells.indices.contains(place), !cells[place].isEmpty, let panel = QLPreviewPanel.shared() else { return }
        previewed = cells[place]
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKey(); window?.makeFirstResponder(self)
        panel.updateController()
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewed.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { previewed[index] as NSURL }

    override func menu(for event: NSEvent) -> NSMenu? {
        let place = place(at: convert(event.locationInWindow, from: nil))
        guard cells.indices.contains(place), !cells[place].isEmpty else { return nil }
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ url: URL? = nil) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self; item.representedObject = url; item.tag = place
            menu.addItem(item)
        }
        if cells[place].count > 1 { add("Open Stack", #selector(menuOpen(_:))) }
        add("Quick Look", #selector(menuPreview(_:)))
        add("Show in Finder", #selector(menuFinder(_:)))
        menu.addItem(.separator())
        for url in cells[place] { add("Remove “\(url.lastPathComponent)”", #selector(removeOne(_:)), url) }
        return menu
    }
    @objc private func menuOpen(_ sender: NSMenuItem) { openStack(sender.tag) }
    @objc private func menuPreview(_ sender: NSMenuItem) { preview(sender.tag) }
    @objc private func menuFinder(_ sender: NSMenuItem) { if cells.indices.contains(sender.tag) { NSWorkspace.shared.activateFileViewerSelecting(cells[sender.tag]) } }
    @objc private func removeOne(_ sender: NSMenuItem) { if let url = sender.representedObject as? URL { store.remove(url, from: open ?? sender.tag) } }
}

// Takes the keyboard after a click on the shelf, without bringing the app to the front.
final class ShelfPanel: NSPanel { override var canBecomeKey: Bool { true } }

// MARK: - App

final class App: NSObject, NSApplicationDelegate {
    let store = ShelfStore()
    lazy var view = ShelfView(store: store)
    lazy var panel: NSPanel = makePanel()
    private var status: NSStatusItem!
    private var monitors: [Any] = []
    private var watch: Timer?
    private var lastDrag = NSPasteboard(name: .drag).changeCount
    private var shownByDrag = false
    private var screenshots: Screenshots?
    private var lastShot: URL?

    func applicationDidFinishLaunching(_ note: Notification) {
        let early = store.places.flatMap { $0 } // files that arrived together with the launch
        store.load(Saved.read())
        store.dropMissing()
        Promised.removeOld(keep: store.places.flatMap { $0 } + early)
        view.onResize = { [weak self] in self?.fit() }
        store.onChange = { [weak self] in self?.changed() }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "tray", accessibilityDescription: "Shelfy")
        status.button?.toolTip = "Shelfy. Right-click for more."
        status.button?.target = self
        status.button?.action = #selector(iconClicked)
        status.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        // Mouse events only: this needs no Accessibility or Input Monitoring permission.
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged, handler: { [weak self] _ in self?.dragMoved() }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown, handler: { [weak self] _ in
            guard let self else { return }
            lastDrag = NSPasteboard(name: .drag).changeCount
            if store.isEmpty { hide() } // a click elsewhere closes an empty shelf
        }) { monitors.append(m) }
        view.refresh()
        setIcon()
        if !early.isEmpty { store.add(early, to: store.firstFree) }
        if UserDefaults.standard.bool(forKey: "screenshots") { startScreenshots() }
    }
    private func setIcon() { status?.button?.image = NSImage(systemSymbolName: store.isEmpty ? "tray" : "tray.full", accessibilityDescription: "Shelfy") }

    // New screenshots gather in one stack, as long as the last one is still on the shelf.
    @discardableResult private func startScreenshots() -> Bool {
        let watcher = Screenshots { [weak self] shots in
            guard let self else { return }
            let place = store.places.firstIndex { files in self.lastShot.map(files.contains) ?? false } ?? store.firstFree
            lastShot = shots.last
            store.add(shots, to: place)
        }
        screenshots = watcher.start() ? watcher : nil
        return screenshots != nil
    }
    @objc private func toggleScreenshots() {
        if screenshots != nil { screenshots = nil } else if !startScreenshots() {
            let alert = NSAlert()
            alert.messageText = "Shelfy cannot see the screenshots folder"
            alert.informativeText = "Allow Shelfy under System Settings > Privacy & Security > Files and Folders, then switch this on again."
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        UserDefaults.standard.set(screenshots != nil, forKey: "screenshots")
    }

    // Files opened with Shelfy, dropped on its icon, or sent from Terminal: open -a Shelfy file1 file2
    func application(_ application: NSApplication, open urls: [URL]) { store.add(urls.filter(\.isFileURL), to: store.firstFree) }

    // Looks at the kind of thing being dragged, never at its content.
    private func dragMoved() {
        let board = NSPasteboard(name: .drag)
        guard board.changeCount != lastDrag else { return }
        lastDrag = board.changeCount
        let wanted = Set([NSPasteboard.PasteboardType.fileURL.rawValue] + NSFilePromiseReceiver.readableDraggedTypes)
        guard (board.types ?? []).contains(where: { wanted.contains($0.rawValue) }) else { return }
        if !panel.isVisible { shownByDrag = true; show() }
        watch?.invalidate()
        watch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] timer in
            guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
            timer.invalidate()
            // Nothing was dropped on it: go back to how it was.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { if let self, self.shownByDrag, NSEvent.pressedMouseButtons & 1 == 0 { self.hide() } }
        }
    }

    private func changed() {
        shownByDrag = false
        Saved.write(store.places)
        view.refresh()
        setIcon()
        if store.isEmpty { hide() } else { show(); fit() }
    }

    private func makePanel() -> NSPanel {
        let panel = ShelfPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true; panel.hidesOnDeactivate = false
        let glass = NSVisualEffectView(frame: view.frame)
        glass.material = .popover; glass.state = .active; glass.blendingMode = .behindWindow
        glass.wantsLayer = true; glass.layer?.cornerRadius = 20; glass.layer?.masksToBounds = true
        view.autoresizingMask = [.width, .height]
        glass.addSubview(view)
        panel.contentView = glass
        return panel
    }

    func show() {
        guard !panel.isVisible else { return }
        view.refresh()
        fit(place: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = 1 }
    }
    func hide() { shownByDrag = false; panel.orderOut(nil) }

    // Hangs under the menu bar icon and grows downwards.
    func fit(place: Bool = false) {
        let screen = place ? nil : panel.screen
        view.useZoom(in: (screen ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 1280, height: 720))
        let size = view.wantedSize
        var top = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
        // Another width: hang it under the icon again.
        if place || size.width != panel.frame.width {
            let mouse = NSEvent.mouseLocation
            guard let screen = screen ?? NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
            let area = screen.visibleFrame
            var middle = area.maxX - size.width / 2 - 8
            // Every screen has its own menu bar with the icon at the same distance from the right.
            if let icon = status?.button?.window?.frame, icon.width > 0,
               let home = NSScreen.screens.first(where: { $0.frame.intersects(icon) }) { middle = screen.frame.maxX - (home.frame.maxX - icon.midX) }
            top = NSPoint(x: min(max(middle - size.width / 2, area.minX + 8), area.maxX - size.width - 8), y: area.maxY - 6)
        }
        let frame = NSRect(x: top.x, y: top.y - size.height, width: size.width, height: size.height)
        if frame != panel.frame { panel.setFrame(frame, display: true) }
        view.stopAsking()
    }

    @objc private func iconClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true { openMenu() } else { toggle() }
    }
    private func openMenu() {
        let menu = makeMenu()
        status.menu = menu
        status.button?.performClick(nil)
        status.menu = nil
    }
    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, on: Bool = true) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: on ? action : nil, keyEquivalent: ""); item.target = self; menu.addItem(item); return item
        }
        _ = add(panel.isVisible ? "Hide Shelfy" : "Show Shelfy", #selector(toggle))
        _ = add("Clear Shelfy", #selector(clear), on: !store.isEmpty)
        _ = add("Bring Back Last Files", #selector(restore), on: !store.lastCleared.isEmpty)
        menu.addItem(.separator())
        let sizes = add("Size", #selector(noAction), on: false), steps = NSMenu()
        for step in ShelfView.zooms.indices {
            let line = NSMenuItem(title: step == 0 ? "1 (Small)" : step == ShelfView.zooms.count - 1 ? "\(step + 1) (Big)" : "\(step + 1)", action: #selector(chooseSize(_:)), keyEquivalent: "")
            line.target = self; line.tag = step; line.state = step == ShelfView.zoom ? .on : .off
            steps.addItem(line)
        }
        sizes.submenu = steps
        add("New Screenshots to Shelfy", #selector(toggleScreenshots)).state = screenshots != nil ? .on : .off
        add("Open at Login", #selector(login)).state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        _ = add("Quit Shelfy", #selector(quit))
        return menu
    }
    @objc private func toggle() { if panel.isVisible { hide() } else { store.dropMissing(); show(); panel.makeKey(); panel.makeFirstResponder(view) } }
    @objc private func noAction() {}
    @objc private func chooseSize(_ sender: NSMenuItem) { if !panel.isVisible { toggle() }; view.setZoom(sender.tag) }
    @objc private func clear() { store.clearAll() }
    @objc private func restore() { store.restore() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func login() {
        do { if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() } }
        catch { NSAlert(error: error).runModal() }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
if CommandLine.arguments.contains("--self-test") { selfTest(delegate) }
app.delegate = delegate
app.run()
