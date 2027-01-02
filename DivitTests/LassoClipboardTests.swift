import XCTest
import PencilKit
import UniformTypeIdentifiers
@testable import Divit

/// Copying, cutting and pasting ink and objects together.
@MainActor
final class LassoClipboardTests: XCTestCase {
    private let paper = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter)
    private let photo = Data("a photo".utf8), sound = Data("a voice".utf8)
    private var board: UIPasteboard { InkClipboard.pasteboard }

    override func setUp() async throws {
        let board = UIPasteboard.withUniqueName()
        InkClipboard.pasteboard = board
        addTeardownBlock { @MainActor in
            InkClipboard.pasteboard = .general
            UIPasteboard.remove(withName: board.name)
        }
    }

    private func line(y: CGFloat) -> PKStroke { stroke(from: CGPoint(x: 100, y: y), to: CGPoint(x: 300, y: y)) }

    private func picture(_ file: String) -> PageItem {
        PageItem(content: .image(file: file), center: CGPoint(x: 300, y: 300), size: CGSize(width: 120, height: 80), rotation: 0.4)
    }

    private func voice(_ file: String) -> PageItem {
        PageItem(content: .voice(VoiceNote(file: file, duration: 3, title: "Hint")), center: CGPoint(x: 150, y: 300), size: CGSize(width: 120, height: 40))
    }

    private var sticker: PageItem {
        PageItem(content: .sticker(Sticker.star.rawValue), center: CGPoint(x: 200, y: 400), size: CGSize(width: 60, height: 60))
    }

    private var label: PageItem {
        PageItem(content: .text(TextBox(string: "Label")), center: CGPoint(x: 350, y: 450), size: CGSize(width: 160, height: 30)).fittedToText()
    }

    /// The pages one under another, as the stack lays them.
    private func frames(_ document: NotebookDocument) -> [UUID: CGRect] {
        Dictionary(uniqueKeysWithValues: document.pages.enumerated().map { ($1.id, CGRect(x: 16, y: 16 + 808 * CGFloat($0), width: 612, height: 792)) })
    }

    /// A notebook opened from disk with its ink in memory. `items` gets the names of the photo's and the sound's files, page by page.
    private func open(ink: [Int: [PKStroke]] = [:], readOnly: Bool = false,
                      items: (_ photo: String, _ sound: String) -> [[PageItem]] = { _, _ in [[]] }) async throws -> NotebookDocument {
        let root = temporaryRoot(self), id = UUID(), package = NotebookPackage(root: root, id: id)
        let photoFile = try await package.writeAsset(photo, ext: "png"), soundFile = try await package.writeAsset(sound, ext: "m4a")
        var pages: [NotebookPage] = []
        for list in items(photoFile, soundFile) {
            var page = paper.newPage()
            page.items = list
            pages.append(page)
        }
        var manifest = NotebookManifest(id: id, title: "Notes", defaults: paper, pages: pages)
        try await package.create(manifest)
        let drawings = Dictionary(uniqueKeysWithValues: ink.map { (pages[$0].id, PKDrawing(strokes: $1)) })
        _ = try await package.write(SaveSnapshot(manifest: manifest, ink: drawings))
        if readOnly {
            manifest.schemaVersion = 99
            try ManifestCodec.encode(manifest).write(to: package.manifestURL)
        }
        let document = try await NotebookDocument.open(id, root: root)
        XCTAssertEqual(document.isReadOnly, readOnly)
        document.undoManager.groupsByEvent = false
        for page in pages { _ = await document.ink(page.id) }
        return document
    }

    /// An empty notebook, with no files.
    private func emptyNotebook() async throws -> NotebookDocument {
        let document = try await open()
        for file in try files(document) { try FileManager.default.removeItem(at: document.package.assetURL(file)) }
        return document
    }

    private func files(_ document: NotebookDocument) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: document.package.assetsDirectory.path(percentEncoded: false)).sorted()
    }

    private func everything(on document: NotebookDocument) -> LassoSelection {
        var all = LassoSelection()
        for page in document.pages {
            if let count = document.loadedInk(page.id)?.strokes.count, count > 0 { all.ink[page.id] = Array(0..<count) }
            if !page.items.isEmpty { all.objects[page.id] = Set(page.items.map(\.id)) }
        }
        return all
    }

    private func step<Value: Sendable>(_ document: NotebookDocument, _ change: @MainActor () async -> Value) async -> Value {
        document.undoManager.beginUndoGrouping()
        let value = await change()
        document.undoManager.endUndoGrouping()
        return value
    }

    private func assertNear(_ one: CGPoint, _ other: CGPoint, within accuracy: CGFloat = 0.01, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(one.x, other.x, accuracy: accuracy, message, line: line)
        XCTAssertEqual(one.y, other.y, accuracy: accuracy, message, line: line)
    }

    // MARK: Copy and paste

    func testAMixedCopyIsPastedAboutThePointInOneStep() async throws {
        let document = try await open(ink: [0: [line(y: 200)]]) { photo, _ in [[self.picture(photo), self.sticker, self.label]] }
        let id = document.pages[0].id, before = document.pages[0].items, kept = try files(document)
        let copied = await document.copyLasso(everything(on: document), frames: frames(document))
        XCTAssertTrue(copied)
        XCTAssertEqual(document.pages[0].items, before)
        XCTAssertFalse(document.undoManager.canUndo, "copying changes nothing")
        XCTAssertFalse(InkClipboard.hasInk, "nothing on screen takes a mixed copy for ink")

        let clipping = try XCTUnwrap(LassoClipboard.clipping())
        let target = CGPoint(x: 320, y: 420), middle = CGPoint(x: clipping.bounds.midX - 16, y: clipping.bounds.midY - 16)
        let pasted = await step(document) { await document.pasteLasso(clipping, onPage: id, at: target) }
        let items = document.pages[0].items, copies = Array(items.dropFirst(3))
        XCTAssertEqual(Array(items.prefix(3)), before)
        XCTAssertEqual(copies.map(\.content), before.map(\.content), "the picture's file is used again")
        XCTAssertEqual(try files(document), kept, "and no other is written")
        XCTAssertEqual(Set(items.map(\.id)).count, 6)
        XCTAssertEqual(pasted, LassoSelection(ink: [id: [1]], objects: [id: Set(copies.map(\.id))]))
        for (was, now) in zip(before, copies) {
            assertNear(now.center, CGPoint(x: was.center.x + target.x - middle.x, y: was.center.y + target.y - middle.y))
            XCTAssertEqual(now.size, was.size)
            XCTAssertEqual(now.rotation, was.rotation)
        }
        let strokes = try XCTUnwrap(document.loadedInk(id)).strokes
        XCTAssertEqual(strokes.count, 2)
        assertNear(CGPoint(x: strokes[1].renderBounds.midX, y: strokes[1].renderBounds.midY),
                   CGPoint(x: strokes[0].renderBounds.midX + target.x - middle.x, y: strokes[0].renderBounds.midY + target.y - middle.y), within: 1)
        XCTAssertEqual(document.undoManager.undoActionName, String(localized: "Paste"))

        document.undoManager.undo()
        XCTAssertEqual(document.pages[0].items, before)
        XCTAssertEqual(document.loadedInk(id)?.strokes.count, 1)
        XCTAssertFalse(document.undoManager.canUndo, "one step")
    }

    func testPartsOfTwoPagesKeepTheirDistanceAndStayOnThePage() async throws {
        let document = try await open(ink: [1: [line(y: 20)]]) { _, _ in
            var low = self.sticker
            low.center.y = 740
            return [[low], []]
        }
        let first = document.pages[0].id, second = document.pages[1].id
        let copied = await document.copyLasso(everything(on: document), frames: frames(document))
        XCTAssertTrue(copied)
        let clipping = try XCTUnwrap(LassoClipboard.clipping())
        let pasted = await step(document) { await document.pasteLasso(clipping, onPage: first, at: .zero) }
        XCTAssertEqual(pasted?.ink, [first: [0]])
        let star = try XCTUnwrap(document.pages[0].items.last), ink = try XCTUnwrap(document.loadedInk(first)).strokes[0].renderBounds
        XCTAssertEqual(ink.midY - star.center.y, 88, accuracy: 1, "as far apart as in the stack")
        XCTAssertGreaterThanOrEqual(star.boundingBox.minY, -0.01, "kept on the page")
        XCTAssertGreaterThanOrEqual(ink.minX, -1)
        XCTAssertEqual(document.loadedInk(second)?.strokes.count, 1)
    }

    func testCopiesOfAGroupArePastedAsAGroupOfTheirOwn() async throws {
        let group = UUID()
        let document = try await open { _, _ in
            var one = self.sticker, two = self.label
            one.group = group
            two.group = group
            return [[one, two]]
        }
        let id = document.pages[0].id
        let copied = await document.copyLasso(everything(on: document), frames: frames(document))
        XCTAssertTrue(copied)
        let clipping = try XCTUnwrap(LassoClipboard.clipping())
        _ = await step(document) { await document.pasteLasso(clipping, onPage: id, at: CGPoint(x: 300, y: 300)) }
        let groups = document.pages[0].items.map(\.group)
        XCTAssertEqual(groups.count, 4)
        XCTAssertNotNil(groups[2])
        XCTAssertNotEqual(groups[2], group)
        XCTAssertEqual(groups[2], groups[3])
    }

    func testFilesGoAlongToAnotherNotebook() async throws {
        let source = try await open { photo, sound in [[self.picture(photo), self.voice(sound)]] }
        let copied = await source.copyLasso(everything(on: source), frames: frames(source))
        XCTAssertTrue(copied)
        let names = source.pages[0].items.flatMap(\.files)
        try FileManager.default.removeItem(at: source.package.url)

        let other = try await emptyNotebook(), id = other.pages[0].id
        let clipping = try XCTUnwrap(LassoClipboard.clipping())
        for _ in 0..<2 {
            let pasted = await step(other) { await other.pasteLasso(clipping, onPage: id, at: CGPoint(x: 300, y: 300)) }
            XCTAssertNotNil(pasted)
        }
        let items = other.pages[0].items
        XCTAssertEqual(items.count, 4)
        let photoFile = try XCTUnwrap(items[0].assetFile), soundFile = try XCTUnwrap(items[1].voice?.file)
        XCTAssertEqual(try Data(contentsOf: other.package.assetURL(photoFile)), photo)
        XCTAssertEqual(try Data(contentsOf: other.package.assetURL(soundFile)), sound)
        XCTAssertEqual([photoFile, soundFile].map { ($0 as NSString).pathExtension }, ["png", "m4a"])
        XCTAssertTrue(Set(names).isDisjoint(with: [photoFile, soundFile]), "under names of their own")
        XCTAssertEqual(items[1].voice?.title, "Hint")
        XCTAssertEqual(items[2].assetFile, photoFile, "a second paste uses the same files")
        XCTAssertEqual(try files(other), [photoFile, soundFile].sorted())
    }

    func testAFileNameFromTheClipboardIsNeverAPath() async throws {
        let document = try await emptyNotebook(), id = document.pages[0].id, name = "../../evil.png"
        let clipping = LassoClipping(ink: PKDrawing(), items: [picture(name)], files: [name: photo])
        let pasted = await step(document) { await document.pasteLasso(clipping, onPage: id, at: CGPoint(x: 300, y: 300)) }
        XCTAssertNotNil(pasted)
        let file = try XCTUnwrap(document.pages[0].items[0].assetFile)
        XCTAssertEqual(try files(document), [file])
        XCTAssertFalse(FileManager.default.fileExists(atPath: document.package.assetURL(name).standardizedFileURL.path(percentEncoded: false)))
    }

    func testACopyThatCannotBePastedWholeIsNotPasted() async throws {
        let document = try await emptyNotebook(), id = document.pages[0].id
        XCTAssertNil(LassoClipboard.clipping(), "nothing is on the clipboard yet")
        let lacking = LassoClipping(ink: PKDrawing(strokes: [line(y: 200)]), items: [picture("a.png")], files: [:])
        XCTAssertTrue(LassoClipboard.copy(lacking))
        XCTAssertNil(LassoClipboard.clipping(), "a file is missing")
        let pasted = await document.pasteLasso(lacking, onPage: id, at: CGPoint(x: 300, y: 300))
        XCTAssertNil(pasted)
        board.setItems([[LassoClipboard.type: Data("not a copy".utf8)]])
        XCTAssertNil(LassoClipboard.clipping())
        XCTAssertTrue(document.pages[0].items.isEmpty)
        XCTAssertEqual(document.loadedInk(id)?.strokes.count, 0)
        XCTAssertFalse(document.undoManager.canUndo)
    }

    func testAReadOnlyNotebookIsCopiedFromAndNotChanged() async throws {
        let document = try await open(ink: [0: [line(y: 200)]], readOnly: true) { photo, _ in [[self.picture(photo)]] }
        let id = document.pages[0].id, all = everything(on: document)
        let cut = await document.cutLasso(all, frames: frames(document))
        XCTAssertFalse(cut)
        XCTAssertNil(LassoClipboard.clipping())
        let copied = await document.copyLasso(all, frames: frames(document))
        XCTAssertTrue(copied)
        let clipping = try XCTUnwrap(LassoClipboard.clipping())
        let pasted = await document.pasteLasso(clipping, onPage: id, at: CGPoint(x: 300, y: 300))
        XCTAssertNil(pasted)
        XCTAssertEqual(document.pages[0].items.count, 1)
        XCTAssertEqual(document.loadedInk(id)?.strokes.count, 1)
    }

    // MARK: Cut

    func testAMixedCutIsOneStepAndCanBePastedBack() async throws {
        let document = try await open(ink: [0: [line(y: 200), line(y: 600)]]) { photo, _ in [[self.picture(photo), self.sticker, self.label]] }
        let id = document.pages[0].id, before = document.pages[0].items
        let selection = LassoSelection(ink: [id: [0]], objects: [id: [before[0].id, before[2].id]])
        let cut = await step(document) { await document.cutLasso(selection, frames: frames(document)) }
        XCTAssertTrue(cut)
        XCTAssertEqual(document.pages[0].items, [before[1]])
        XCTAssertEqual(document.loadedInk(id)?.strokes.count, 1)
        XCTAssertEqual(document.undoManager.undoActionName, String(localized: "Cut"))
        document.undoManager.undo()
        XCTAssertEqual(document.pages[0].items, before)
        XCTAssertEqual(document.loadedInk(id)?.strokes.count, 2)
        XCTAssertFalse(document.undoManager.canUndo, "one step")
        document.undoManager.redo()
        XCTAssertEqual(document.pages[0].items, [before[1]])

        let clipping = try XCTUnwrap(LassoClipboard.clipping())
        let pasted = await step(document) { await document.pasteLasso(clipping, onPage: id, at: CGPoint(x: 300, y: 300)) }
        XCTAssertEqual(pasted?.ink, [id: [1]])
        XCTAssertEqual(document.pages[0].items.map(\.content), [before[1], before[0], before[2]].map(\.content))
        XCTAssertEqual(document.loadedInk(id)?.strokes.count, 2)
    }

    func testNothingIsCutWhenAFileCannotBeRead() async throws {
        let document = try await open(ink: [0: [line(y: 200)]]) { photo, _ in [[self.picture(photo), self.sticker]] }
        let id = document.pages[0].id, before = document.pages[0].items
        try FileManager.default.removeItem(at: document.package.assetURL(try XCTUnwrap(before[0].assetFile)))
        board.string = "what was there"
        let cut = await document.cutLasso(everything(on: document), frames: frames(document))
        XCTAssertFalse(cut)
        let copied = await document.copyLasso(everything(on: document), frames: frames(document))
        XCTAssertFalse(copied)
        XCTAssertEqual(board.string, "what was there")
        XCTAssertEqual(document.pages[0].items, before)
        XCTAssertEqual(document.loadedInk(id)?.strokes.count, 1)
        XCTAssertFalse(document.undoManager.canUndo)
    }

    // MARK: Ink alone

    func testInkAloneIsCopiedAsTheLassoCopiesItToday() async throws {
        let document = try await open(ink: [0: [line(y: 100), line(y: 200)]]), id = document.pages[0].id
        let flow = UserDefaults.standard.object(forKey: SettingsKey.pageFlow)
        UserDefaults.standard.set(PageFlow.continuous.rawValue, forKey: SettingsKey.pageFlow)
        addTeardownBlock { UserDefaults.standard.set(flow, forKey: SettingsKey.pageFlow) }
        let toolbox = Toolbox(defaults: nil)
        let session = EditorSession(document: document), controller = PageStackController(session: session, toolbox: toolbox)
        session.canvas = controller
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 834, height: 1194)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in window.isHidden = true }
        controller.view.layoutIfNeeded()
        await waitUntil { controller.canvas(forPage: 0)?.isLoaded == true }
        toolbox.take(.lasso)
        controller.catchInk(inside: [CGPoint(x: 96, y: 96), CGPoint(x: 336, y: 96), CGPoint(x: 336, y: 136), CGPoint(x: 96, y: 136)])
        XCTAssertEqual(session.inkSelectionCount, 1)
        controller.copyInkSelection()
        let today = try XCTUnwrap(InkClipboard.ink()), types = board.types
        let size = try XCTUnwrap(board.data(forPasteboardType: UTType.png.identifier).flatMap(UIImage.init(data:))).size

        board.items = []
        let selection = LassoSelection(ink: [id: [0]])
        let copied = await document.copyLasso(selection, frames: frames(document))
        XCTAssertTrue(copied)
        let ink = try XCTUnwrap(InkClipboard.ink())
        XCTAssertTrue(InkLasso.sameStrokes(ink, today))
        XCTAssertEqual(ink.bounds, today.bounds)
        XCTAssertEqual(Set(board.types), Set(types))
        XCTAssertEqual(try XCTUnwrap(board.data(forPasteboardType: UTType.png.identifier).flatMap(UIImage.init(data:))).size, size)
        XCTAssertNil(LassoClipboard.clipping())
        XCTAssertEqual(document.loadedInk(id)?.strokes.count, 2)

        let cut = await step(document) { await document.cutLasso(selection, frames: frames(document)) }
        XCTAssertTrue(cut)
        XCTAssertEqual(document.loadedInk(id)?.strokes.count, 1)
        XCTAssertEqual(InkClipboard.ink()?.strokes.count, 1)
        XCTAssertEqual(document.undoManager.undoActionName, String(localized: "Cut Ink"))
    }
}
