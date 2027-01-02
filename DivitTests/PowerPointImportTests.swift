import XCTest
import PDFKit
import SwiftData
import Network
@testable import Divit

/// A PowerPoint file is turned into pages to look at first, and into a notebook only when it is imported.
@MainActor
final class PowerPointImportTests: XCTestCase {
    private typealias Slide = OfficeFixtures.Slide

    private var container: ModelContainer?

    private func makeStore() throws -> LibraryStore {
        let schema = LibraryIndex.schema
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        self.container = container
        return LibraryStore(root: temporaryRoot(self), context: container.mainContext)
    }

    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = temporaryRoot(self).url.appending(path: name)
        try data.write(to: url)
        return url
    }

    private func prepare(_ url: URL, limits: OfficeLimits = .standard) async throws -> OfficeDraft {
        let draft = try await OfficeImport.prepare(url, limits: limits)
        addTeardownBlock { draft.discard() }
        return draft
    }

    private func assertRefused(_ url: URL, limits: OfficeLimits = .standard, as expected: OfficeImportError,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await prepare(url, limits: limits)
            XCTFail("the file must be refused", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? OfficeImportError, expected, "\(error)", file: file, line: line)
        }
    }

    /// The text of each page of a PDF, on one line.
    private func texts(_ pdf: URL) throws -> [String] {
        let document = try XCTUnwrap(PDFDocument(url: pdf))
        return (0..<document.pageCount).map { index in
            (document.page(at: index)?.string ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }

    private func draftFolders() throws -> Set<String> {
        let names = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path(percentEncoded: false))
        return Set(names.filter { $0.hasPrefix("\(ExportFolder.Kind.office.rawValue)-") })
    }

    // MARK: Preparing

    func testAHiddenSlideIsNeitherCountedNorConverted() async throws {
        let slides = [Slide(text: "Opening remarks"), Slide(text: "Secret figures", isHidden: true), Slide(text: "Closing words")]
        let draft = try await prepare(file("Talk.pptx", OfficeFixtures.powerPoint(slides)))
        XCTAssertEqual(draft.name, "Talk")
        XCTAssertEqual(draft.pageCount, 2)
        XCTAssertEqual(draft.pageSizes, Array(repeating: CGSize(width: 960, height: 540), count: 2), "as large as the file says")
        XCTAssertEqual(try texts(draft.pdf), ["Opening remarks", "Closing words"])
        XCTAssertEqual(draft.missingWords, [])
    }

    func testAPreviewShowsTheSlideToItsEdges() async throws {
        let slide = Slide(text: "Night sky", background: "101030", color: "FFFFFF")
        let draft = try await prepare(file("Dark.pptx", OfficeFixtures.powerPoint([slide])))
        let preview = await draft.preview(page: 0, width: 320)
        let picture = try XCTUnwrap(preview?.cgImage)
        XCTAssertEqual(picture.width, 320)
        XCTAssertEqual(picture.height, 180, "in the slide's own proportions")

        var bytes = [UInt8](repeating: 0, count: 320 * 180 * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 320 * 4,
                                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(picture, in: CGRect(x: 0, y: 0, width: 320, height: 180))
        }
        /// A pixel's red, green and blue.
        func colors(_ x: Int, _ y: Int) -> ArraySlice<UInt8> { bytes[(y * 320 + x) * 4..<(y * 320 + x) * 4 + 3] }
        func isDark(_ x: Int, _ y: Int) -> Bool { colors(x, y).allSatisfy { $0 < 80 } }
        for x in 0..<320 { XCTAssertTrue(isDark(x, 0) && isDark(x, 179), "the top and bottom edges at \(x)") }
        for y in 0..<180 { XCTAssertTrue(isDark(0, y) && isDark(319, y), "the side edges at \(y)") }
        let white = (0..<320 * 180).count(where: { place in colors(place % 320, place / 320).allSatisfy { $0 > 230 } })
        XCTAssertGreaterThan(white, 20, "the text is white, not grey")

        let none = await draft.preview(page: 1, width: 320), before = await draft.preview(page: -1, width: 320)
        XCTAssertNil(none)
        XCTAssertNil(before)
    }

    func testPreparingAFileAddsNothingToTheLibrary() async throws {
        let store = try makeStore()
        let draft = try await prepare(file("Talk.pptx", OfficeFixtures.powerPoint([Slide(text: "Opening")])))
        XCTAssertEqual(draft.pageCount, 1)
        XCTAssertEqual(try store.context.fetchCount(FetchDescriptor<NotebookRecord>()), 0)
        XCTAssertEqual(store.root.packageIDs(), [])
    }

    func testNoTemporaryFilesAreLeftAfterDiscardingFailingOrCancelling() async throws {
        let before = try draftFolders()
        let talk = try file("Talk.pptx", OfficeFixtures.powerPoint([Slide(text: "Opening")]))
        let draft = try await prepare(talk)
        XCTAssertEqual(try draftFolders().subtracting(before).count, 1)
        draft.discard()
        XCTAssertEqual(try draftFolders(), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.pdf.path(percentEncoded: false)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.original.path(percentEncoded: false)))

        await assertRefused(try file("Broken.pptx", Data("not a presentation".utf8)), as: .damaged)
        XCTAssertEqual(try draftFolders(), before)

        let cancelled = Task { try await OfficeImport.prepare(talk) }
        cancelled.cancel()
        do {
            try await cancelled.value.discard()
            XCTFail("a cancelled conversion must not give a draft")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(try draftFolders(), before)
    }

    func testAFileWhoseNotesMasterIsNotListedIsDamaged() async throws {
        let slides = [Slide(text: "Opening", notes: "Say hello")]
        await assertRefused(try file("Notes.pptx", OfficeFixtures.powerPoint(slides, listsNotesMaster: false)), as: .damaged)
        let listed = try await prepare(file("Listed.pptx", OfficeFixtures.powerPoint(slides)))
        XCTAssertEqual(try texts(listed.pdf), ["Opening"], "the same file with its master listed is fine, and the notes aren't shown")
    }

    func testMoreShownSlidesThanTheLimitAreTooLarge() async throws {
        var limits = OfficeLimits.standard
        limits.pages = 2
        let two = [Slide(text: "One"), Slide(text: "Two"), Slide(text: "Hidden", isHidden: true)]
        let draft = try await prepare(file("Two.pptx", OfficeFixtures.powerPoint(two)), limits: limits)
        XCTAssertEqual(draft.pageCount, 2, "a hidden slide doesn't count")
        await assertRefused(try file("Three.pptx", OfficeFixtures.powerPoint(two + [Slide(text: "Three")])), limits: limits, as: .tooLarge)
    }

    func testAPictureOnAWebServerIsNeverFetched() async throws {
        let requests = Counter(), isReady = Counter()
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            requests.add()
            connection.cancel()
        }
        listener.stateUpdateHandler = { if $0 == .ready { isReady.add() } }
        listener.start(queue: .global())
        defer { listener.cancel() }
        await waitUntil { isReady.count > 0 }
        let port = try XCTUnwrap(listener.port)

        let slide = Slide(text: "Opening", linkedPicture: "http://127.0.0.1:\(port.rawValue)/picture.png")
        let draft = try await prepare(file("Linked.pptx", OfficeFixtures.powerPoint([slide])))
        XCTAssertEqual(draft.pageCount, 1)
        XCTAssertEqual(requests.count, 0)

        // The server was there all along: a connection from the test does reach it.
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        connection.start(queue: .global())
        defer { connection.cancel() }
        await waitUntil { requests.count > 0 }
        XCTAssertGreaterThan(requests.count, 0)
    }

    // MARK: Importing

    func testAnImportedPresentationHasAPageForEachShownSlide() async throws {
        let store = try makeStore()
        let slides = [Slide(text: "Opening remarks"), Slide(text: "Secret figures", isHidden: true), Slide(text: "Main findings"), Slide(text: "Closing words")]
        let draft = try await prepare(file("Spring Talk.pptx", OfficeFixtures.powerPoint(slides)))
        let id = try await store.importOffice(draft, folder: nil)

        XCTAssertEqual(store.record(id)?.title, "Spring Talk")
        XCTAssertEqual(store.root.packageIDs(), [id])
        let package = NotebookPackage(root: store.root, id: id)
        let pages = try await package.readManifest().manifest.pages
        XCTAssertEqual(pages.map(\.size), draft.pageSizes)
        let file = try XCTUnwrap(pages.first?.background.assetFile)
        XCTAssertEqual(pages.map(\.background), (0..<3).map { PageBackground.pdf(file: file, index: $0) })
        XCTAssertEqual(try texts(package.assetURL(file)), ["Opening remarks", "Main findings", "Closing words"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.pdf.path(percentEncoded: false)), "the draft's files go once it is in")
    }

    func testADraftStaysAfterAnImportThatFailed() async throws {
        let store = try makeStore()
        let draft = try await prepare(file("Talk.pptx", OfficeFixtures.powerPoint([Slide(text: "Opening")])))
        let aside = draft.original.deletingLastPathComponent().appending(path: "aside")
        try FileManager.default.moveItem(at: draft.original, to: aside)
        do {
            try await store.importOffice(draft, folder: nil)
            XCTFail("the original can't be kept, so the import must fail")
        } catch {}
        XCTAssertEqual(store.root.packageIDs(), [])

        try FileManager.default.moveItem(at: aside, to: draft.original)
        let id = try await store.importOffice(draft, folder: nil)
        XCTAssertEqual(store.root.packageIDs(), [id], "and it can be tried again")
    }

    func testTheOneWordOnASlideIsFoundAsItWasTyped() async throws {
        let store = try makeStore()
        // Too pale to be read off a picture of the slide, so only its own text can give the word.
        let slide = Slide(text: "Mitosis", color: "FEFEFE")
        let id = try await store.importOffice(prepare(file("Cells.pptx", OfficeFixtures.powerPoint([slide]))), folder: nil)
        await waitUntil { !store.searchText(for: id).isEmpty }
        XCTAssertEqual(store.searchText(for: id), "Mitosis")
    }

    func testTheOriginalStaysWithTheNotebookThroughEditingAndClosing() async throws {
        let store = try makeStore()
        let source = try file("Talk.pptx", OfficeFixtures.powerPoint([Slide(text: "Opening"), Slide(text: "Closing")]))
        let contents = try Data(contentsOf: source)
        let id = try await store.importOffice(prepare(source), folder: nil)
        try FileManager.default.removeItem(at: source)
        let package = NotebookPackage(root: store.root, id: id)
        let unnamed = try await package.writeAsset(Data([1, 2, 3]), ext: "bin")

        let document = try await DocumentRegistry.shared.open(id, root: store.root, scene: nil) { [weak store] document in
            document.onSaved = { store?.index($0) }
        }
        document.insertPages([.template(.grid, color: .white, size: .letter)], at: 1)
        await document.finishPendingWork()
        let isSaved = await document.flush()
        XCTAssertTrue(isSaved)
        DocumentRegistry.shared.unregister(id, document: document)
        await document.collectGarbage()
        XCTAssertFalse(FileManager.default.fileExists(atPath: package.assetURL(unnamed).path(percentEncoded: false)), "files that nothing names are cleared away")

        let pages = try await package.readManifest().manifest.pages
        XCTAssertEqual(pages.count, 3)
        let original = try XCTUnwrap(pages[0].original)
        XCTAssertEqual(pages.map(\.original), [original, nil, original])
        XCTAssertEqual(original.name, "Talk.pptx")
        XCTAssertEqual(try Data(contentsOf: package.assetURL(original.file)), contents)
    }

    func testAPresentationFromGoogleSlidesComesInTheSameWay() async throws {
        let store = try makeStore()
        // Google packs its exports in its own way, gives every slide notes, and has slides of 10 by 5.625 inches.
        let slides = [Slide(text: "Shared plan", notes: ""), Slide(text: "Next steps", notes: "")]
        let export = try OfficeFixtures.powerPoint(slides, packing: .google, size: (width: 9_144_000, height: 5_143_500))
        let draft = try await prepare(file("Plan.pptx", export))
        XCTAssertEqual(draft.pageSizes, Array(repeating: CGSize(width: 720, height: 405), count: 2))
        XCTAssertEqual(draft.missingWords, [])

        let id = try await store.importOffice(draft, folder: nil)
        let package = NotebookPackage(root: store.root, id: id)
        let pages = try await package.readManifest().manifest.pages
        XCTAssertEqual(pages.count, 2)
        let file = try XCTUnwrap(pages.first?.background.assetFile)
        XCTAssertEqual(try texts(package.assetURL(file)), ["Shared plan", "Next steps"])
    }

    // MARK: Missing words

    func testOnlyWordsThatNoPageHasAreMissing() {
        func missing(_ document: String, _ pages: String) -> [String] { OfficeWords.missing(from: document, in: pages) }
        XCTAssertEqual(missing("One two, three. Two (four)", "three one"), ["two", "four"], "each once, in order, without the marks around it")
        XCTAssertEqual(missing("art", "part of a cart"), ["art"], "a part of another word isn't the word")
        XCTAssertEqual(missing("Straße ÉCOLE Title", "STRASSE école TITLE"), [])
        XCTAssertEqual(missing("office file", "o\u{FB03}ce \u{FB01}le"), [], "ligatures")
        XCTAssertEqual(missing("photosynthesis well-known", "photo-\nsynthe\nsis well-\nknown"), [], "broken over lines")
        XCTAssertEqual(missing("photosynthesis", "photo\nsynth"), ["photosynthesis"])
        XCTAssertEqual(missing("hy\u{AD}phen", "hyphen"), [], "a soft hyphen doesn't show")
        XCTAssertEqual(missing("你好世界 再见", "你好\n世界"), ["再见"])
        XCTAssertEqual(missing("– • 1", "1"), [], "marks are not words")
        XCTAssertEqual(missing("", ""), [])
        XCTAssertEqual(missing("lost", ""), ["lost"])
    }
}

/// Counts from any queue.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0

    var count: Int { lock.withLock { number } }
    func add() { lock.withLock { number += 1 } }
}
