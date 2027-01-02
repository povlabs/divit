import XCTest
import PencilKit
@testable import Divit

/// What is in a table's cells is searched: typed words where their cell lies, and handwriting read with the page's own.
@MainActor
final class TableSearchTests: XCTestCase {
    private let paper = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter)
    private let center = CGPoint(x: 300, y: 400)

    // MARK: Helpers

    /// Two rows of two columns, 120 and 80 wide and 40 tall, with nothing in them.
    private func makeTable() -> PageTable {
        PageTable(columns: [120, 80].map { PageTable.Line(length: $0) }, rows: [40, 40].map { PageTable.Line(length: $0) })
    }

    private func add(_ text: String = "", ink: String? = nil, row: Int, column: Int, to table: inout PageTable) {
        table.cells.append(PageTable.Cell(row: table.rows[row].id, column: table.columns[column].id, text: text, ink: ink))
    }

    private func item(_ table: PageTable, center: CGPoint? = nil, scale: CGFloat = 1.5, rotation: CGFloat = 0) -> PageItem {
        PageItem(table: table, center: center ?? self.center, size: CGSize(width: table.size.width * scale, height: table.size.height * scale), rotation: rotation)
    }

    private func page(_ items: [PageItem]) -> NotebookPage {
        var page = paper.newPage()
        page.items = items
        return page
    }

    private func makePackage(_ page: NotebookPage) async throws -> NotebookPackage {
        let manifest = NotebookManifest(title: "Tables", defaults: paper, pages: [page])
        let package = NotebookPackage(root: temporaryRoot(self), id: manifest.id)
        try await package.create(manifest)
        return package
    }

    private func write(_ strokes: [PKStroke], in package: NotebookPackage) async throws -> String {
        let file = try await package.writeObjectInk(PKDrawing(strokes: strokes))
        return try XCTUnwrap(file)
    }

    /// Recognition runs at utility priority, so a test asks for it from a task of that priority, as ScanTests does.
    private func index(_ package: NotebookPackage, _ pages: [NotebookPage]) async -> String {
        await withCheckedContinuation { continuation in
            Task.detached(priority: .utility) {
                continuation.resume(returning: await HandwritingIndexer.shared.index(HandwritingIndexer.Job(package: package, pages: pages)))
            }
        }
    }

    private func start(of stroke: PKStroke) throws -> CGPoint {
        try XCTUnwrap(stroke.path.first).location.applying(stroke.transform)
    }

    private func assertEqual(_ point: CGPoint, _ other: CGPoint, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(point.x, other.x, accuracy: 0.1, message, file: file, line: line)
        XCTAssertEqual(point.y, other.y, accuracy: 0.1, message, file: file, line: line)
    }

    // MARK: Typed words

    func testAWordInACellIsFoundInItsCellOfATurnedTable() async throws {
        var table = makeTable()
        add("Newton", row: 1, column: 1, to: &table)
        add("Mass", row: 1, column: 0, to: &table)
        add("Force", row: 0, column: 1, to: &table)
        let page = self.page([item(table, rotation: .pi / 2)])
        XCTAssertEqual(page.typedText, "Force\nMass\nNewton", "row by row from the top")

        let package = try await makePackage(page), text = await index(package, [page])
        XCTAssertTrue(text.contains("Newton"), "the library's search text has it")

        let document = try await NotebookDocument.open(package.id, root: package.root)
        let finder = NotebookFinder(document: document)
        finder.delay = .zero
        finder.search("newton")
        await waitUntil { !finder.isSearching }
        XCTAssertEqual(finder.matches.count, 1)
        // On the page the table is 300 × 120. The cell is 180 to 300 across and 60 to 120 down, so 30 to 150 and 0 to 60
        // from the centre. A quarter turn clockwise takes (x, y) to (-y, x).
        let rect = try XCTUnwrap(finder.matches.first).rect
        assertEqual(rect.origin, CGPoint(x: center.x - 60, y: center.y + 30))
        XCTAssertEqual(rect.width, 60, accuracy: 0.1)
        XCTAssertEqual(rect.height, 120, accuracy: 0.1)
    }

    // MARK: Handwriting

    func testCellInkJoinsThePagesOwnWhereItsCellShowsIt() async throws {
        let package = try await makePackage(paper.newPage())
        let file = try await write([dot(at: CGPoint(x: 40, y: 20))], in: package)
        var table = makeTable()
        add(ink: file, row: 1, column: 1, to: &table)
        let own = PKDrawing(strokes: [dot(at: CGPoint(x: 50, y: 60)), dot(at: CGPoint(x: 90, y: 60))])
        // The stroke starts 150 across and 60 down the table: 225 and 90 on the page, so 75 and 30 from its centre.
        for (rotation, place) in [(CGFloat.zero, CGPoint(x: center.x + 75, y: center.y + 30)), (CGFloat.pi / 2, CGPoint(x: center.x - 30, y: center.y + 75))] {
            let writing = page([item(table, rotation: rotation)]).writing(with: own, assets: package.assetsDirectory)
            XCTAssertEqual(writing.strokes.count, 3)
            for (stroke, before) in zip(writing.strokes, own.strokes) {
                XCTAssertEqual(stroke.renderBounds, before.renderBounds, "the page's own strokes stay as they were")
            }
            assertEqual(try start(of: XCTUnwrap(writing.strokes.last)), place)
        }
    }

    func testCellInkOnACutWhiteboardLiesWithTheBoardsInk() async throws {
        let package = try await makePackage(paper.newPage()), middle = Whiteboard.center
        let file = try await write([dot(at: CGPoint(x: 40, y: 20))], in: package)
        var table = makeTable()
        add(ink: file, row: 1, column: 1, to: &table)
        var board = NotebookPage.board(template: .blank, color: .white)
        let place = CGPoint(x: middle.x + 2500, y: middle.y + 1800)
        board.items = [item(table, center: place)]
        let own = PKDrawing(strokes: [dot(at: middle)]), sheet = Whiteboard.whole(board, ink: own)
        XCTAssertNotNil(sheet.cut)
        for page in [board, sheet] {
            let writing = page.writing(with: own, assets: package.assetsDirectory)
            XCTAssertEqual(writing.strokes.count, 2)
            assertEqual(try start(of: XCTUnwrap(writing.strokes.first)), CGPoint(x: middle.x - 10, y: middle.y))
            assertEqual(try start(of: XCTUnwrap(writing.strokes.last)), CGPoint(x: place.x + 75, y: place.y + 30))
        }
    }

    func testInkPastTheCellsBorderIsNotReadOverTheNextCell() async throws {
        let package = try await makePackage(paper.newPage())
        let across = stroke(from: CGPoint(x: 60, y: 20), to: CGPoint(x: 180, y: 20)), hidden = dot(at: CGPoint(x: 160, y: 20))
        let file = try await write([across, hidden], in: package)
        var table = makeTable()
        add(ink: file, row: 0, column: 0, to: &table)
        let writing = page([item(table, scale: 1)]).writing(with: PKDrawing(), assets: package.assetsDirectory)
        XCTAssertEqual(writing.strokes.count, 1, "a stroke wholly outside its cell doesn't show")
        XCTAssertNotNil(writing.strokes.first?.mask, "and one that crosses the border is cut there")
    }

    func testMissingAndDamagedCellInkLeavesThePagesInk() async throws {
        let package = try await makePackage(paper.newPage())
        let damaged = try await package.writeAsset(Data("not ink".utf8), ext: "pkdrawing")
        var table = makeTable()
        add(ink: "gone.pkdrawing", row: 0, column: 0, to: &table)
        add(ink: damaged, row: 1, column: 1, to: &table)
        let own = PKDrawing(strokes: [dot(at: CGPoint(x: 50, y: 60))])
        XCTAssertEqual(page([item(table)]).writing(with: own, assets: package.assetsDirectory), own)
    }

    func testHandwritingOnlyInACellIsReadAndFoundInPlace() async throws {
        let package = try await makePackage(paper.newPage())
        var table = PageTable(columns: [PageTable.Line(length: 100), PageTable.Line(length: 400)], rows: [PageTable.Line(length: 120)])
        let file = try await write(BlockLetters.strokes("HELLO", origin: CGPoint(x: 40, y: 30)), in: package)
        add(ink: file, row: 0, column: 1, to: &table)
        var manifest = try await package.readManifest().manifest
        manifest.pages[0].items = [item(table, scale: 1)]
        try await package.writeManifest(manifest)
        let page = manifest.pages[0]
        XCTAssertNil(page.inkHash)

        let text = await index(package, [page])
        let saved = await package.readText(page.id)
        try XCTSkipIf(saved == nil || text.isEmpty, "text recognition isn't available on this simulator")
        XCTAssertTrue(text.localizedCaseInsensitiveContains("hello"), "read as \(text)")

        let cell = CGRect(x: center.x - 150, y: center.y - 60, width: 400, height: 120)
        let words = PageWords.read(page, ink: PKDrawing(), package: package, unsaved: false)
        XCTAssertTrue(words.contains { $0.text.localizedCaseInsensitiveContains("hello") && cell.contains($0.start) }, "a PDF's hidden words")

        let document = try await NotebookDocument.open(package.id, root: package.root)
        let finder = NotebookFinder(document: document)
        finder.delay = .zero
        finder.search("hello")
        await waitUntil { !finder.isSearching }
        XCTAssertEqual(finder.matches.count, 1)
        XCTAssertTrue(cell.contains(try XCTUnwrap(finder.matches.first).rect))
    }

    // MARK: When a page is read again

    func testNewCellInkReadsThePageAgainAndMovingTheTableDoesNot() async throws {
        var table = makeTable()
        add(ink: "a.pkdrawing", row: 0, column: 0, to: &table)
        let placed = item(table), before = self.page([placed]), package = try await makePackage(before)
        func changed(_ change: (inout PageItem) -> Void) -> NotebookPage {
            var page = before, item = placed
            change(&item)
            page.items = [item]
            return page
        }
        // A reading nobody could have made, so it only stays while the page counts as read.
        let reading = HandwritingIndexer.header(for: before) + "Zebra crossing"
        try await package.writeText(reading, pageID: before.id)

        let moved = changed {
            $0.center.x += 40
            $0.rotation = 0.3
            $0.size = CGSize(width: $0.size.width * 2, height: $0.size.height * 2)
        }
        _ = await index(package, [moved])
        var text = await package.readText(before.id)
        XCTAssertEqual(text, reading, "moved, turned and scaled")

        let wider = changed { $0.updateTable { $0.resizeColumn($0.columns[0].id, to: 200) } }
        XCTAssertNotEqual(HandwritingIndexer.header(for: wider), HandwritingIndexer.header(for: before), "a wider cell may show more of its ink")

        let rewritten = changed { $0.updateTable { $0.setInk("b.pkdrawing", bottom: 0, row: $0.rows[0].id, column: $0.columns[0].id) } }
        _ = await index(package, [rewritten])
        text = await package.readText(before.id)
        XCTAssertEqual(text, HandwritingIndexer.header(for: rewritten), "read again, and its ink isn't there")
    }

    func testAPageWithoutATableKeepsItsStampAndItsText() throws {
        var page = self.page([PageItem(content: .text(TextBox(string: " Oats\n")), center: center, size: CGSize(width: 120, height: 24)),
                         PageItem(content: .image(file: "A.png"), center: center, size: CGSize(width: 80, height: 80))])
        page.inkHash = "abc"
        XCTAssertEqual(page.typedText, "Oats")
        func hash(_ text: String) -> String { String(fnv1a(text), radix: 16) }
        XCTAssertEqual(HandwritingIndexer.header(for: page), "#ink:abc+\(hash("Oats"))+pic\(hash("A.png"))\n")
        let ink = PKDrawing(strokes: [dot(at: center)])
        XCTAssertEqual(page.writing(with: ink, assets: FileManager.default.temporaryDirectory), ink)
    }
}
