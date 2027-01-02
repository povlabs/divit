import XCTest
import PencilKit
@testable import Divit

/// Pages saved as templates: what the file holds and refuses, what a page gives to one, and what a page made from one keeps.
@MainActor
final class PageTemplateTests: XCTestCase {
    private func pdf(_ sizes: [CGSize]) -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: sizes[0])).pdfData { context in
            for size in sizes {
                context.beginPage(withBounds: CGRect(origin: .zero, size: size), pageInfo: [:])
                UIColor.black.setFill()
                context.fill(CGRect(x: 10, y: 10, width: 40, height: 20))
            }
        }
    }

    private func picture(_ color: UIColor) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 60, height: 80), format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 80))
        }
    }

    private func drawing(_ count: Int) -> PKDrawing {
        PKDrawing(strokes: (0..<count).map { dot(at: CGPoint(x: 100, y: 100 + CGFloat($0) * 30)) })
    }

    private func grid(_ name: String = "Grid", ink: PKDrawing? = nil) -> PageTemplate {
        PageTemplate(name: name, paper: .pattern(.grid, .sage), size: PageSize.a5.points, ink: ink)
    }

    private func makeDocument(_ root: StorageRoot, pages: [NotebookPage], ink: [UUID: PKDrawing] = [:]) async throws -> NotebookDocument {
        let manifest = NotebookManifest(title: "Diary of secrets", defaults: PageDefaults(template: .narrowRuled, paperColor: .white, pageSize: .letter), pages: pages)
        let package = NotebookPackage(root: root, id: manifest.id)
        try await package.create(manifest)
        if !ink.isEmpty { _ = try await package.write(SaveSnapshot(manifest: manifest, ink: ink)) }
        return try await NotebookDocument.open(manifest.id, root: root)
    }

    /// The template's file with some of its keys changed.
    private func file(_ template: PageTemplate, _ changes: [String: JSONValue]) throws -> Data {
        let object = try XCTUnwrap(JSONValue.parse(template.encoded()).objectValue)
        return try JSONValue.object(object.merging(changes) { $1 }).serialized()
    }

    private func assertFails(_ data: Data, _ expected: PageTemplate.Failure, _ message: String, line: UInt = #line) {
        XCTAssertThrowsError(try PageTemplate.decode(data), message, line: line) {
            XCTAssertEqual($0 as? PageTemplate.Failure, expected, message, line: line)
        }
    }

    private func assertRefuses(_ expected: PageTemplate.Failure, page: UUID, of document: NotebookDocument, line: UInt = #line) async {
        do {
            try await document.saveTemplate(fromPage: page, named: "Refused", keepInk: true)
            XCTFail("the page was saved", line: line)
        } catch {
            XCTAssertEqual(error as? PageTemplate.Failure, expected, line: line)
        }
        XCTAssertTrue(TemplateShelf.list(document.package.root).isEmpty, "nothing is added", line: line)
    }

    private func assertSize(_ size: CGSize, _ expected: CGSize, line: UInt = #line) {
        XCTAssertEqual(size.width, expected.width, accuracy: 0.01, line: line)
        XCTAssertEqual(size.height, expected.height, accuracy: 0.01, line: line)
    }

    private func pdfDocument(_ data: Data) throws -> CGPDFDocument {
        try XCTUnwrap(CGPDFDocument(XCTUnwrap(CGDataProvider(data: data as CFData))))
    }

    // MARK: The file

    func testATemplateReadsBackAsItWasSaved() throws {
        let root = temporaryRoot(self)
        let papers: [PageTemplate.Paper] = [.pattern(.cornell, .kraft), .file(pdf([PageSize.a4.points]), ext: "pdf"), .file(picture(.systemTeal), ext: "png")]
        for paper in papers {
            let template = PageTemplate(name: "Week: 1/2", paper: paper, size: PageSize.a4.points, ink: drawing(3))
            try TemplateShelf.save(template, to: root)
            let read = try TemplateShelf.read(template.id, in: root)
            XCTAssertEqual(read.id, template.id)
            XCTAssertEqual(read.name, "Week: 1/2")
            XCTAssertEqual(read.paper, paper)
            XCTAssertEqual(read.size, template.size)
            XCTAssertEqual(read.ink?.strokes.count, 3)
        }
        XCTAssertEqual(TemplateShelf.list(root).count, 3)

        let plain = grid(ink: PKDrawing())
        XCTAssertNil(try JSONValue.parse(plain.encoded())["ink"], "an empty drawing isn't ink")
    }

    func testADamagedFileIsCalledDamaged() throws {
        let whole = try grid(ink: drawing(2)).encoded()
        assertFails(whole.prefix(whole.count / 2), .damaged, "cut short")
        assertFails(Data(), .damaged, "empty")
        let junk = JSONValue.string(Data("not what it says".utf8).base64EncodedString())
        for ext in ["pdf", "jpg", "png"] {
            assertFails(try file(grid(), ["paper": .object(["data": junk, "ext": .string(ext)])]), .damaged, "a broken \(ext)")
        }
        assertFails(try file(grid(), ["paper": .object(["data": .string("%%%"), "ext": .string("pdf")])]), .damaged, "not base64")
        assertFails(try file(grid(), ["paper": .null]), .damaged, "no paper")
        assertFails(try file(grid(), ["ink": junk]), .damaged, "broken ink")
        assertFails(try file(grid(), ["width": .number(0)]), .damaged, "no width")
        assertFails(try file(grid(), ["height": .number(40_000)]), .damaged, "no page is this tall")
        XCTAssertFalse(try XCTUnwrap(PageTemplate.Failure.damaged.errorDescription).isEmpty)
    }

    func testAFileFromANewerVersionIsCalledNewer() throws {
        let next = JSONValue.number(Double(PageTemplate.currentVersion + 1))
        assertFails(try file(grid(), ["version": next]), .newer, "a later version")
        assertFails(try file(grid(), ["version": next, "paper": .string("something else"), "width": .null]), .newer, "whatever else it holds")
        XCTAssertNotEqual(PageTemplate.Failure.newer.errorDescription, PageTemplate.Failure.damaged.errorDescription)
    }

    func testAnUnknownPatternOrColourIsCalledNewer() throws {
        assertFails(try file(grid(), ["paper": .object(["pattern": .string("hexagons"), "color": .string("white")])]), .newer, "a pattern")
        assertFails(try file(grid(), ["paper": .object(["pattern": .string("grid"), "color": .string("neon")])]), .newer, "a colour")
    }

    // MARK: The shelf

    func testADamagedFileIsLeftOutOfTheListAndLeftOnDisk() throws {
        let root = temporaryRoot(self)
        let week = grid("Week"), day = grid("Day"), broken = grid("Broken")
        for template in [week, day, broken] { try TemplateShelf.save(template, to: root) }
        let url = TemplateShelf.url(broken.id, in: root), damage = Data("{".utf8)
        try damage.write(to: url)

        XCTAssertEqual(TemplateShelf.list(root).map(\.name), ["Day", "Week"])
        XCTAssertThrowsError(try TemplateShelf.save(broken, to: root)) { XCTAssertEqual($0 as? PageTemplate.Failure, .damaged) }
        XCTAssertEqual(try Data(contentsOf: url), damage, "it is never written over")

        TemplateShelf.remove(week.id, in: root)
        XCTAssertThrowsError(try TemplateShelf.read(week.id, in: root)) { XCTAssertEqual($0 as? PageTemplate.Failure, .missing) }
    }

    func testYourTemplatesComeBeforeYourPapersAndTheBuiltInOnes() throws {
        let root = temporaryRoot(self)
        try TemplateShelf.save(grid("Week 10"), to: root)
        try TemplateShelf.save(grid("Week 2"), to: root)
        try PaperShelf.add(image: picture(.systemTeal), name: "Agenda", to: root)
        let names = PaperChoice.list(root).map { choice in
            switch choice {
            case .template(let template): "template \(template.name)"
            case .paper(let paper): "paper \(paper.name)"
            case .builtIn(let pattern): "built-in \(pattern.rawValue)"
            }
        }
        XCTAssertEqual(Array(names.prefix(3)), ["template Week 2", "template Week 10", "paper Agenda"])
        XCTAssertEqual(names.dropFirst(3).sorted(), PaperTemplate.allCases.map { "built-in \($0.rawValue)" }.sorted())
    }

    // MARK: Saving a page

    /// A page with everything on it that a template must leave behind, and the words and sounds to look for.
    private func privatePage() -> (page: NotebookPage, secrets: [String]) {
        var page = NotebookPage.template(.dotted, color: .ivory, size: .a5)
        page.items = [
            PageItem(content: .text(TextBox(string: "typed words")), center: CGPoint(x: 100, y: 100), size: CGSize(width: 120, height: 40)),
            PageItem(content: .voice(VoiceNote(file: "spoken.m4a", duration: 3, title: "said aloud")), center: CGPoint(x: 100, y: 200), size: CGSize(width: 120, height: 40)),
        ]
        page.notes = "remember to smile"
        page.tags = ["surgery"]
        return (page, ["typed words", "spoken.m4a", "said aloud", "remember to smile", "surgery", "Diary of secrets",
                       Data("sound of a voice".utf8).base64EncodedString()])
    }

    func testAPageSavedWithoutItsInkGivesOnlyItsPaperAndSize() async throws {
        let root = temporaryRoot(self)
        let (page, secrets) = privatePage()
        let document = try await makeDocument(root, pages: [page], ink: [page.id: drawing(2)])
        try Data("sound of a voice".utf8).write(to: document.package.assetURL("spoken.m4a"))

        let saved = try await document.saveTemplate(fromPage: page.id, named: " Dots ", keepInk: false)
        let read = try TemplateShelf.read(saved.id, in: root)
        XCTAssertEqual(read.name, "Dots")
        XCTAssertEqual(read.paper, .pattern(.dotted, .ivory))
        XCTAssertEqual(read.size, PageSize.a5.points)
        XCTAssertNil(read.ink)

        let data = try Data(contentsOf: TemplateShelf.url(saved.id, in: root))
        XCTAssertEqual(try XCTUnwrap(JSONValue.parse(data).objectValue).keys.sorted(), ["height", "id", "name", "paper", "version", "width"])
        let text = String(decoding: data, as: UTF8.self)
        for secret in secrets { XCTAssertFalse(text.contains(secret), secret) }
    }

    func testAPageSavedWithItsInkGivesEveryStrokeAndNothingElse() async throws {
        let root = temporaryRoot(self)
        let (page, secrets) = privatePage()
        let document = try await makeDocument(root, pages: [page], ink: [page.id: drawing(2)])
        document.saveDelay = .seconds(60)
        document.maxSaveLatency = .seconds(60)
        let before = await document.ink(page.id)
        XCTAssertEqual(before.strokes.count, 2)
        document.canvasDidChangeInk(page.id, to: drawing(3))
        XCTAssertTrue(document.hasUnsavedInk(page.id))

        let saved = try await document.saveTemplate(fromPage: page.id, named: "Dots", keepInk: true)
        XCTAssertEqual(try TemplateShelf.read(saved.id, in: root).ink?.strokes.count, 3, "the stroke that isn't on disk yet as well")
        let data = try Data(contentsOf: TemplateShelf.url(saved.id, in: root))
        XCTAssertEqual(try XCTUnwrap(JSONValue.parse(data).objectValue).keys.sorted(), ["height", "id", "ink", "name", "paper", "version", "width"])
        let text = String(decoding: data, as: UTF8.self)
        for secret in secrets { XCTAssertFalse(text.contains(secret), secret) }
    }

    func testAPageOfALongPDFBringsOnlyItself() async throws {
        let root = temporaryRoot(self)
        let middle = CGSize(width: 400, height: 300)
        let page = NotebookPage(background: .pdf(file: "book.pdf", index: 1), paperColor: .white, size: middle)
        let document = try await makeDocument(root, pages: [page])
        try pdf([PageSize.letter.points, middle, PageSize.a4.points]).write(to: document.package.assetURL("book.pdf"))

        let saved = try await document.saveTemplate(fromPage: page.id, named: "Sheet", keepInk: false)
        let read = try TemplateShelf.read(saved.id, in: root)
        guard case .file(let data, "pdf") = read.paper else { return XCTFail("the paper is a PDF") }
        let sheet = try pdfDocument(data)
        XCTAssertEqual(sheet.numberOfPages, 1)
        assertSize(PageRenderer.displaySize(of: try XCTUnwrap(sheet.page(at: 1))), middle)
        XCTAssertEqual(read.size, middle)
    }

    func testAWhiteboardIsRefused() async throws {
        let board = NotebookPage.board(template: .dotted, color: .white)
        let document = try await makeDocument(temporaryRoot(self), pages: [board])
        await assertRefuses(.whiteboard, page: board.id, of: document)
        XCTAssertTrue(try XCTUnwrap(PageTemplate.Failure.whiteboard.errorDescription).localizedCaseInsensitiveContains("whiteboard"))
    }

    func testAPageThisVersionCantReadIsRefused() async throws {
        let pattern = NotebookPage(background: .template("hexagons"), paperColor: .white, size: PageSize.letter.points)
        var colour = NotebookPage.template(.grid, color: .white, size: .letter)
        colour.paperColorRaw = "neon"
        let gone = NotebookPage(background: .image(file: "gone.jpg"), paperColor: .white, size: PageSize.letter.points)
        let document = try await makeDocument(temporaryRoot(self), pages: [pattern, colour, gone])
        for page in [pattern, colour, gone] { await assertRefuses(.unsupportedPage, page: page.id, of: document) }
    }

    // MARK: Using a template

    func testAPageKeepsItsPaperAndInkWhenItsTemplateIsChangedAndDeleted() async throws {
        let root = temporaryRoot(self)
        let sheet = pdf([PageSize.a4.points])
        let onPDF = PageTemplate(name: "Sheet", paper: .file(sheet, ext: "pdf"), size: PageSize.a4.points, ink: drawing(2))
        let onGrid = grid(ink: drawing(1))
        let document = try await makeDocument(root, pages: [.template(.narrowRuled, color: .white, size: .letter)])
        let session = EditorSession(document: document)
        for template in [onPDF, onGrid] {
            try TemplateShelf.save(template, to: root)
            try await session.addPage(after: document.pages.count - 1, saved: template)
        }
        XCTAssertEqual(session.currentPage, 2)
        XCTAssertEqual(document.newPage(after: 1).background, document.pages[1].background, "the next page continues the paper")
        XCTAssertFalse(document.pages[1].hasPDFText, "its words aren't read on every page")

        for template in [onPDF, onGrid] {
            try TemplateShelf.save(PageTemplate(id: template.id, name: "Changed", paper: .pattern(.music, .blush), size: PageSize.letter.points), to: root)
            TemplateShelf.remove(template.id, in: root)
        }
        let saved = await document.flush()
        XCTAssertTrue(saved)

        let reopened = try await NotebookDocument.open(document.id, root: root)
        XCTAssertEqual(reopened.pages.count, 3)
        let first = reopened.pages[1], second = reopened.pages[2]
        XCTAssertEqual(try Data(contentsOf: reopened.package.assetURL(XCTUnwrap(first.background.assetFile))), sheet)
        assertSize(first.size, PageSize.a4.points)
        XCTAssertEqual(second.template, .grid)
        XCTAssertEqual(second.paperColor, .sage)
        assertSize(second.size, PageSize.a5.points)
        let inks = (await reopened.ink(first.id), await reopened.ink(second.id))
        XCTAssertEqual(inks.0.strokes.count, 2)
        XCTAssertEqual(inks.1.strokes.count, 1)
    }

    func testAddingAPageFromATemplateIsOneUndoStep() async throws {
        let document = try await makeDocument(temporaryRoot(self), pages: [.template(.narrowRuled, color: .white, size: .letter)])
        document.undoManager.groupsByEvent = false
        let session = EditorSession(document: document)
        document.undoManager.beginUndoGrouping()
        try await session.addPage(after: 0, saved: grid(ink: drawing(2)))
        document.undoManager.endUndoGrouping()
        let added = document.pages[1].id

        document.undoManager.undo()
        XCTAssertEqual(document.pages.count, 1)
        XCTAssertFalse(document.undoManager.canUndo)
        document.undoManager.redo()
        XCTAssertEqual(document.pages.last?.id, added)
        let ink = await document.ink(added)
        XCTAssertEqual(ink.strokes.count, 2)
    }

    func testANewPageHasATemplatesNewPaperAndAnOldPageItsOldPaper() async throws {
        let root = temporaryRoot(self)
        let old = picture(.systemTeal), new = picture(.systemRed)
        var template = PageTemplate(name: "Photo", paper: .file(old, ext: "png"), size: PageSize.letter.points)
        let document = try await makeDocument(root, pages: [.template(.narrowRuled, color: .white, size: .letter)])
        let session = EditorSession(document: document)
        try await session.addPage(after: 0, saved: template)
        try await session.addPage(after: 1, saved: template)
        XCTAssertEqual(document.pages[2].background, document.pages[1].background, "the same paper is kept once")

        template.paper = .file(new, ext: "png")
        try await session.addPage(after: 2, saved: template)
        let papers = try document.pages.dropFirst().map { try Data(contentsOf: document.package.assetURL(XCTUnwrap($0.background.assetFile))) }
        XCTAssertEqual(papers, [old, old, new])
    }
}
