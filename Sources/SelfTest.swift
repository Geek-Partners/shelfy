// Run with: Shelf --self-test <folder for pictures>. Uses its own temporary files and a private pasteboard.
import AppKit

// Stands in for the system during a drag, so the real drop code runs at a chosen point.
private final class FakeDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard, draggingLocation: NSPoint, draggingSource: Any?
    init(_ board: NSPasteboard, at point: NSPoint, from source: Any? = nil) { draggingPasteboard = board; draggingLocation = point; draggingSource = source }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .generic] }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

func selfTest(_ app: App) -> Never {
    var failed = 0
    func check(_ name: String, _ ok: Bool) { print(ok ? "ok  " : "FAIL", name); if !ok { failed += 1 } }
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("shelf-test-\(UUID().uuidString)")
    try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let files = ["Offer.txt", "מסמך בעברית.txt", "a very long file name that will not fit.txt", "four.txt", "five.txt"].map { dir.appendingPathComponent($0) }
    files.forEach { try! Data("test".utf8).write(to: $0) }
    let board = NSPasteboard(name: .init("shelf-test"))
    let store = app.store, view = app.view
    _ = app.panel
    let zoomBefore = ShelfView.zoom
    ShelfView.zoom = 0; app.fit()
    store.onChange = { view.refresh(); app.fit() }
    view.onResize = { app.fit() }

    func info(_ place: Int, own: Bool = false) -> FakeDrag {
        let area = view.frame(of: place)
        return FakeDrag(board, at: view.convert(NSPoint(x: area.midX + 20, y: area.midY - 15), to: nil), from: own ? view : nil)
    }
    func drop(_ urls: [URL], on place: Int) -> Bool {
        board.clearContents(); board.writeObjects(urls as [NSURL])
        return view.draggingEntered(info(place)) == .copy && view.performDragOperation(info(place))
    }
    func moveInside(_ from: Int, _ to: Int) -> Bool {
        view.startDrag(from)
        let op = view.draggingEntered(info(to, own: true))
        let ok = !op.isEmpty && view.performDragOperation(info(to, own: true))
        view.draggingExited(nil); view.finishDrag(accepted: ok)
        return ok
    }
    let out = CommandLine.arguments.last.map { URL(fileURLWithPath: $0) }
    func picture(_ name: String) {
        guard let out, CommandLine.arguments.last != "--self-test" else { return }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        for (mode, look, white) in [("light", NSAppearance.Name.aqua, 0.96), ("dark", .darkAqua, 0.17)] {
            view.appearance = NSAppearance(named: look)
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: rep)
            let image = NSImage(size: view.bounds.size)
            image.lockFocus(); NSColor(white: white, alpha: 1).setFill(); view.bounds.fill()
            rep.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil); image.unlockFocus()
            try? NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("\(name)-\(mode).png"))
        }
        view.appearance = nil
    }
    func counts() -> [Int] { store.places.map(\.count) }

    check("starts with three free places", counts() == [0, 0, 0])
    picture("v2-empty")
    check("a file lands on the place it is dropped on", drop([files[0]], on: 1) && counts() == [0, 1, 0])
    check("a second file goes to a different place", drop([files[1]], on: 0) && counts() == [1, 1, 0])
    check("a file dropped on a filled place becomes a stack", drop([files[2]], on: 1) && counts() == [1, 2, 0])
    check("the same file is not added twice to a stack", drop([files[2]], on: 1) && counts() == [1, 2, 0])
    check("a full row opens a new row", drop([files[3], files[4]], on: 2) && counts() == [1, 2, 2, 0, 0, 0])
    check("the shelf grew for the new row", view.bounds.height == ShelfView.size(places: 6).height && app.panel.frame.height == view.bounds.height)
    board.clearContents(); board.writeObjects([files[0]] as [NSURL])
    _ = view.draggingEntered(info(3)); picture("v2-stacks"); view.draggingExited(nil)

    let items = view.dragItems(of: 1)
    board.clearContents(); board.writeObjects(items.compactMap { $0.item as? NSPasteboardWriting })
    let received = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    check("a stack leaves with all its files, in order", received.map(\.lastPathComponent) == [files[0], files[2]].map(\.lastPathComponent))
    view.startDrag(1); view.finishDrag(accepted: false)
    check("a cancelled drag keeps the stack", counts() == [1, 2, 2, 0, 0, 0])
    view.startDrag(1); view.finishDrag(accepted: true)
    check("dragging a stack out empties only its place", counts() == [1, 0, 2])
    store.restore()
    check("bring back returns the stack", counts().prefix(3) == [1, 2, 2])
    check("a stack can move to a free place", moveInside(1, 4) && store.places[1].isEmpty && store.places[4].count == 2)
    check("a stack dropped on another joins it", moveInside(4, 0) && store.places[0].count == 3)
    check("a stack dropped on itself stays", !moveInside(0, 0) && store.places[0].count == 3)
    check("a drop between places goes to the nearest", view.place(at: NSPoint(x: view.frame(of: 0).maxX + 1, y: 60)) == 0 && view.place(at: NSPoint(x: view.frame(of: 1).minX - 1, y: 60)) == 1)
    board.clearContents(); board.setString("just text", forType: .string)
    check("plain text is refused", !view.performDragOperation(info(1)) && store.places[1].isEmpty)
    try! fm.removeItem(at: files[4]); store.dropMissing()
    check("a deleted file leaves the shelf", store.places[2].count == 1)
    view.removeAllClicked()
    check("Remove All asks first", !store.isEmpty)
    picture("v2-ask")
    view.stopAsking(); view.removeAllClicked()
    check("Remove All asks again after the time is up", !store.isEmpty)
    view.removeAllClicked(); check("the second click removes everything", store.isEmpty && store.places.count == 3)
    store.restore(); check("bring back returns every stack", counts().prefix(2) == [3, 1])
    check("original files are untouched", files.prefix(4).allSatisfy { (try? String(contentsOf: $0, encoding: .utf8)) == "test" })

    // An open stack
    func middle(_ cell: Int) -> NSPoint { let area = view.frame(of: cell); return NSPoint(x: area.midX, y: area.midY) }
    view.click(0, at: middle(0))
    check("a click opens a stack, one file in each cell", view.open == 0 && view.cells.map(\.count) == [1, 1, 1])
    picture("v3-open")
    board.clearContents(); board.writeObjects(view.dragItems(of: 1).compactMap { $0.item as? NSPasteboardWriting })
    check("one file leaves alone", (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).count == 1)
    let taken = view.cells[1][0]
    view.startDrag(1); view.finishDrag(accepted: false)
    check("a cancelled drag keeps the file in the stack", store.places[0].count == 3)
    view.startDrag(1); view.finishDrag(accepted: true)
    check("only the file that was taken leaves the stack", store.places[0].count == 2 && !store.places[0].contains(taken) && view.open == 0)
    check("a file dropped on an open stack joins it", drop([taken], on: 2) && store.places[0].count == 3 && store.places[1].count == 1)
    view.startDrag(0); check("a file of the open stack is not dropped on itself", view.draggingEntered(info(1, own: true)).isEmpty); view.finishDrag(accepted: false)
    let many = (0..<20).map { dir.appendingPathComponent("many \($0).txt") }
    many.forEach { try! Data("test".utf8).write(to: $0) }
    store.add(many, to: 0)
    check("a big stack shows fifteen files", view.cells.count == 15)
    picture("v3-many")
    view.turnOn(); check("and the rest on the next page", view.cells.count == 8 && view.page == 1)
    view.closeStack(); check("Back shows all places", view.open == nil && counts().prefix(2) == [23, 1])
    view.click(1, at: middle(1)); check("a click on a single file does not open it", view.open == nil)
    picture("v3-marked")
    view.click(0, at: middle(0)); store.places[0].dropLast().forEach { store.remove($0, from: 0) }
    check("a stack with one file left closes", view.open == nil && store.places[0].count == 1)

    // After a restart
    let suite = "shelf-test-\(UUID().uuidString)", saved = UserDefaults(suiteName: suite)!
    let renamed = dir.appendingPathComponent("renamed.txt"), gone = dir.appendingPathComponent("gone.txt")
    try! Data("test".utf8).write(to: gone)
    Saved.write([[files[0], gone], [], [files[1], files[2]]], to: saved)
    try! fm.moveItem(at: files[0], to: renamed); try! fm.removeItem(at: gone)
    let again = Saved.read(from: saved).map { $0.map(\.lastPathComponent) }
    check("files come back to their places, a renamed one too, a deleted one not", again == [["renamed.txt"], [], [files[1], files[2]].map(\.lastPathComponent)])
    saved.removePersistentDomain(forName: suite)
    let inbox = dir.appendingPathComponent("received"), old = Date().addingTimeInterval(-30 * 86_400)
    for name in ["kept", "old"] {
        try! fm.createDirectory(at: inbox.appendingPathComponent(name), withIntermediateDirectories: true)
        try! Data("x".utf8).write(to: inbox.appendingPathComponent("\(name)/mail.txt"))
        try! fm.setAttributes([.modificationDate: old], ofItemAtPath: inbox.appendingPathComponent(name).path)
    }
    Promised.removeOld(keep: [inbox.appendingPathComponent("kept/mail.txt")], in: inbox)
    check("an old attachment still on the shelf is kept", fm.fileExists(atPath: inbox.path + "/kept/mail.txt") && !fm.fileExists(atPath: inbox.path + "/old"))

    // Screenshots
    let shotsFolder = dir.appendingPathComponent("shots")
    try! fm.createDirectory(at: shotsFolder, withIntermediateDirectories: true)
    var shots: [String] = []
    let clean = dir.appendingPathComponent("cleanshot"), copies = dir.appendingPathComponent("copies")
    try! fm.createDirectory(at: clean.appendingPathComponent("media_before"), withIntermediateDirectories: true)
    var arrived: [URL] = []
    let watcher = Screenshots(system: shotsFolder, cleanShot: clean, received: copies) { arrived += $0; shots += $0.map(\.lastPathComponent) }
    check("the screenshots folder is watched", watcher.start())
    let hidden = shotsFolder.appendingPathComponent(".shot.png")
    try! Data("x".utf8).write(to: hidden)
    _ = setxattr(hidden.path, "com.apple.metadata:kMDItemIsScreenCapture", "1", 1, 0, 0)
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    try! fm.moveItem(at: hidden, to: shotsFolder.appendingPathComponent("shot.png"))
    try! Data("x".utf8).write(to: shotsFolder.appendingPathComponent("other.png"))
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    check("a new screenshot is found, another picture is not", shots == ["shot.png"])
    shots = []; arrived = []
    let capture = clean.appendingPathComponent("media_new"), recording = clean.appendingPathComponent("media_film")
    for folder in [capture, recording] { try! fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    try! Data("picture".utf8).write(to: capture.appendingPathComponent("CleanShot 1.png"))
    try! Data("film".utf8).write(to: recording.appendingPathComponent("CleanShot 2.mp4"))
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    check("a CleanShot picture arrives, a recording does not", shots == ["CleanShot 1.png"])
    try! fm.removeItem(at: capture)
    check("it stays after CleanShot clears its own copy", arrived.first.map { fm.fileExists(atPath: $0.path) } == true)
    // Zoom
    store.clearAll()
    var widths: [CGFloat] = [], centered = true
    for step in ShelfView.zooms.indices {
        view.setZoom(step)
        widths.append(app.panel.frame.width)
        centered = centered && view.bounds.size == app.panel.frame.size && app.panel.frame.size == view.wantedSize
    }
    check("five sizes, each bigger than the one before", widths.count == 5 && zip(widths, widths.dropFirst()).allSatisfy(<) && centered)
    check("at the biggest size only smaller can be clicked", view.smaller.isEnabled && !view.bigger.isEnabled)
    view.zoomIn(); check("a click past the end changes nothing", ShelfView.zoom == 4)
    check("a drop still lands on its place when big", drop([files[1], files[2]], on: 0) && drop([files[3]], on: 2) && counts().prefix(3) == [2, 0, 1])
    picture("v4-big")
    view.useZoom(in: NSSize(width: 1280, height: 250))
    check("it shrinks to fit a low screen", view.wantedSize.height <= 250 && view.wantedSize.width < widths[4])
    view.setZoom(1); picture("v4-second")
    view.setZoom(0); view.removeAllClicked(); check("the question never covers the zoom buttons", view.bigger.isHidden || view.bigger.frame.maxX < view.removeAll.frame.minX); picture("v4-ask"); view.stopAsking()
    check("and the zoom buttons come back", !view.smaller.isHidden && !view.smaller.isEnabled); picture("v4-small")
    ShelfView.zoom = zoomBefore
    board.releaseGlobally(); try? fm.removeItem(at: dir)
    print(failed == 0 ? "ALL PASSED" : "\(failed) FAILED"); exit(failed == 0 ? 0 : 1)
}
