import XCTest
import PDFKit
import PencilKit
@testable import Divit

/// A table in exported PDFs, images and SVGs, on a whiteboard's sheet and in thumbnail names, and what VoiceOver says of its cells.
@MainActor
final class TableArtTests: XCTestCase {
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

    private func makePackage() async throws -> NotebookPackage {
        let manifest = NotebookManifest(title: "Tables", defaults: paper, pages: [paper.newPage()])
        let package = NotebookPackage(root: temporaryRoot(self), id: manifest.id)
        try await package.create(manifest)
        return package
    }

    private func write(_ strokes: [PKStroke], in package: NotebookPackage) async throws -> String {
        let file = try await package.writeObjectInk(PKDrawing(strokes: strokes))
        return try XCTUnwrap(file)
    }

    private func page(_ items: [PageItem], color: PaperColor = .white) -> NotebookPage {
        var page = NotebookPage.template(.blank, color: color, size: .letter)
        page.items = items
        return page
    }

    private func input(_ page: NotebookPage, in package: NotebookPackage) -> NotebookExporter.Input {
        .init(title: "Tables", pages: [page], inMemoryInk: [:], package: package)
    }

    /// Grey levels of a picture of a page, asked for in points of the page.
    private struct Gray {
        let width: Int, height: Int, scale: CGFloat
        private var values: [UInt8]

        init(_ image: CGImage, pageWidth: CGFloat) {
            (width, height, scale) = (image.width, image.height, CGFloat(image.width) / pageWidth)
            values = [UInt8](repeating: 0, count: width * height)
            let (w, h) = (width, height)
            values.withUnsafeMutableBytes { buffer in
                CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                          bitmapInfo: 0)!.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }

        private func levels(in rect: CGRect) -> [UInt8] {
            let rows = max(Int(rect.minY * scale), 0)..<min(Int((rect.maxY * scale).rounded(.up)), height)
            let columns = max(Int(rect.minX * scale), 0)..<min(Int((rect.maxX * scale).rounded(.up)), width)
            return rows.flatMap { y in columns.map { values[y * width + $0] } }
        }

        func darkest(in rect: CGRect) -> UInt8 { levels(in: rect).min() ?? 255 }
        func lightest(in rect: CGRect) -> UInt8 { levels(in: rect).max() ?? 0 }
    }

    private func picture(of page: NotebookPage, ink: PKDrawing = PKDrawing(), in package: NotebookPackage) throws -> Gray {
        let image = PageRenderer.image(of: page, ink: ink, assets: package.assetsDirectory, width: page.size.width, scale: 2)
        return Gray(try XCTUnwrap(image.cgImage), pageWidth: page.size.width)
    }

    /// A rectangle in the table's own points, where an upright table shows it on the page.
    private func onPage(_ rect: CGRect, of item: PageItem, scale: CGFloat = 1.5) -> CGRect {
        rect.applying(CGAffineTransform(scaleX: scale, y: scale).concatenating(item.placement))
    }

    /// The inside of a cell, clear of its lines.
    private func inside(row: Int, column: Int) -> CGRect {
        CGRect(x: column == 0 ? 0 : 120, y: CGFloat(row) * 40, width: column == 0 ? 120 : 80, height: 40).insetBy(dx: 2, dy: 2)
    }

    // MARK: Exports

    func testAPDFHoldsTheWordsOfEachCell() async throws {
        let package = try await makePackage()
        var table = makeTable()
        add("Newton", row: 1, column: 1, to: &table)
        add("Force", row: 0, column: 0, to: &table)
        let url = try await NotebookExporter.export(input(page([item(table)]), in: package)) { _ in }
        let document = try XCTUnwrap(PDFDocument(url: url))
        for word in ["Force", "Newton"] {
            let found = try XCTUnwrap(document.findString(word, withOptions: []).first, word)
            XCTAssertEqual(found.string, word)
        }
    }

    func testAnImageShowsTheWordsTheInkAndTheLines() async throws {
        let package = try await makePackage()
        let file = try await write([dot(at: CGPoint(x: 40, y: 20))], in: package)
        var table = makeTable()
        add("Force", row: 0, column: 0, to: &table)
        add(ink: file, row: 1, column: 1, to: &table)
        let placed = item(table), page = page([placed])
        let urls = try await NotebookExporter.exportImages(input(page, in: package)) { _ in }
        let data = try Data(contentsOf: XCTUnwrap(urls.first))
        let shown = Gray(try XCTUnwrap(UIImage(data: data)?.cgImage), pageWidth: page.size.width)

        XCTAssertLessThan(shown.darkest(in: onPage(inside(row: 0, column: 0), of: placed)), 100, "the words")
        XCTAssertLessThan(shown.darkest(in: onPage(CGRect(x: 155, y: 55, width: 10, height: 10), of: placed)), 100, "the ink, where it was written in the cell")
        XCTAssertEqual(shown.darkest(in: onPage(inside(row: 0, column: 1), of: placed)), 255, "an empty cell")
        XCTAssertEqual(shown.darkest(in: onPage(inside(row: 1, column: 0), of: placed)), 255, "an empty cell")
        for x in [0.5, 120, 199.5] {
            XCTAssertLessThan(shown.darkest(in: onPage(CGRect(x: x - 0.5, y: 30, width: 1, height: 1), of: placed)), 200, "the line at \(x) across")
        }
        for y in [0.5, 40, 79.5] {
            XCTAssertLessThan(shown.darkest(in: onPage(CGRect(x: 100, y: y - 0.5, width: 1, height: 1), of: placed)), 200, "the line at \(y) down")
        }
    }

    func testWideInkKeepsItsSizeAndIsCutAtTheCellsBorder() async throws {
        let package = try await makePackage()
        let file = try await write([stroke(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 190, y: 20))], in: package)
        var table = makeTable()
        add(ink: file, row: 0, column: 0, to: &table)
        let placed = item(table), shown = try picture(of: page([placed]), in: package)
        func darkest(_ x: CGFloat, width: CGFloat) -> UInt8 { shown.darkest(in: onPage(CGRect(x: x, y: 15, width: width, height: 10), of: placed)) }
        XCTAssertEqual(darkest(3, width: 4), 255, "squashed, it would start here")
        XCTAssertLessThan(darkest(50, width: 4), 100)
        XCTAssertLessThan(darkest(112, width: 4), 100, "it runs up to the border")
        XCTAssertEqual(shown.darkest(in: onPage(inside(row: 0, column: 1), of: placed)), 255, "nothing in the next cell")
    }

    func testInkThatCantBeReadLeavesTheRestOfTheTable() async throws {
        let package = try await makePackage()
        let damaged = try await package.writeAsset(Data("not ink".utf8), ext: "pkdrawing")
        for file in ["gone.pkdrawing", "../manifest.json", damaged] {
            var table = makeTable()
            add("Force", row: 0, column: 0, to: &table)
            add(ink: file, row: 1, column: 1, to: &table)
            let placed = item(table), shown = try picture(of: page([placed]), in: package)
            XCTAssertLessThan(shown.darkest(in: onPage(inside(row: 0, column: 0), of: placed)), 100, file)
            XCTAssertEqual(shown.darkest(in: onPage(inside(row: 1, column: 1), of: placed)), 255, file)
        }
    }

    func testATableIsLightOnAChalkboard() async throws {
        let package = try await makePackage()
        let file = try await write([dot(at: CGPoint(x: 40, y: 20))], in: package)
        var table = makeTable()
        add("Force", row: 0, column: 0, to: &table)
        add(ink: file, row: 1, column: 1, to: &table)
        let placed = item(table), shown = try picture(of: page([placed], color: .chalkboard), in: package)
        XCTAssertGreaterThan(shown.lightest(in: onPage(inside(row: 0, column: 0), of: placed)), 170, "the words")
        XCTAssertGreaterThan(shown.lightest(in: onPage(inside(row: 1, column: 1), of: placed)), 170, "the ink")
        XCTAssertLessThan(shown.lightest(in: onPage(inside(row: 0, column: 1), of: placed)), 100, "an empty cell")
    }

    func testAWhiteboardsSheetTakesInATableFarFromTheWriting() async throws {
        let package = try await makePackage(), middle = Whiteboard.center
        let placed = item(makeTable(), center: CGPoint(x: middle.x + 2500, y: middle.y + 1800), rotation: 0.4)
        var board = NotebookPage.board(template: .blank, color: .white)
        board.items = [placed]
        let ink = PKDrawing(strokes: [dot(at: middle)]), sheet = Whiteboard.whole(board, ink: ink)
        let shown = try XCTUnwrap(sheet.items.first)
        XCTAssertTrue(CGRect(origin: .zero, size: sheet.size).contains(shown.boundingBox))
        let image = PageRenderer.image(of: board, ink: ink, assets: package.assetsDirectory, width: sheet.size.width)
        let gray = Gray(try XCTUnwrap(image.cgImage), pageWidth: sheet.size.width)
        let size = placed.size
        for corner in [CGPoint.zero, CGPoint(x: size.width, y: 0), CGPoint(x: 0, y: size.height), CGPoint(x: size.width, y: size.height)] {
            let point = corner.applying(shown.placement)
            XCTAssertLessThan(gray.darkest(in: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)), 220, "the corner at \(corner)")
        }
    }

    func testAnSVGHasAPictureOfTheTableWithItsWords() async throws {
        let package = try await makePackage()
        var table = makeTable()
        add("Newton", row: 1, column: 0, to: &table)
        add("Force & mass", row: 0, column: 1, to: &table)
        let data = PageSVG.data(for: page([item(table)]), ink: PKDrawing(), assets: package.assetsDirectory, title: "Tables")
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("<image id=\"item-1\""))
        XCTAssertTrue(text.contains("<desc>Force &amp; mass\nNewton</desc>"), "the words row by row from the top")
    }

    // MARK: Pages without a table

    /// The name a version that didn't draw tables kept a page's thumbnail under.
    private func nameBefore(_ page: NotebookPage) throws -> String {
        guard case .template(let raw) = page.background else { throw XCTSkip("a ruled page is meant") }
        let items = try page.extra["items"].map { "|i:" + String(decoding: try $0.serialized(pretty: false), as: UTF8.self) } ?? ""
        return String(fnv1a("t:\(raw)|\(page.paperColorRaw)|\(Int(page.size.width))x\(Int(page.size.height))\(items)"), radix: 16).prefix(8).description
    }

    func testOnlyAPageWithATableGetsANewThumbnailName() throws {
        let tabled = page([item(makeTable())])
        XCTAssertNotEqual(tabled.appearanceKey, try nameBefore(tabled))
        let plain = page([PageItem(content: .text(TextBox(string: "Oats")), center: center, size: CGSize(width: 120, height: 24))])
        XCTAssertEqual(plain.appearanceKey, try nameBefore(plain))
    }

    func testAnUnknownObjectChangesNothingInThePicture() async throws {
        let package = try await makePackage()
        let red = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        let file = try await package.writeAsset(red, ext: "png")
        let known = [PageItem(content: .image(file: file), center: CGPoint(x: 150, y: 150), size: CGSize(width: 80, height: 80)),
                     PageItem(content: .text(TextBox(string: "Oats")), center: CGPoint(x: 300, y: 200), size: CGSize(width: 120, height: 24))]
        let chart = try XCTUnwrap(PageItem(json: .object(["id": .string(UUID().uuidString), "kind": .string("chart"), "x": .number(300), "y": .number(400),
                                                         "w": .number(200), "h": .number(100)])))
        XCTAssertFalse(chart.isDrawn)
        XCTAssertTrue(known.allSatisfy(\.isDrawn))
        let ink = PKDrawing(strokes: [dot(at: CGPoint(x: 300, y: 400))]), with = page(known + [chart])
        func png(_ page: NotebookPage) -> Data? {
            PageRenderer.image(of: page, ink: ink, assets: package.assetsDirectory, width: page.size.width).pngData()
        }
        XCTAssertNotNil(png(with))
        XCTAssertEqual(png(with), png(page(known)))
        XCTAssertEqual(with.appearanceKey, try nameBefore(with))
    }

    // MARK: VoiceOver

    func testEachCellSaysWhereItIsAndWhatIsInIt() {
        var table = makeTable()
        add("Force", row: 0, column: 0, to: &table)
        add(ink: "a.pkdrawing", row: 0, column: 1, to: &table)
        add(" Mass\n", ink: "b.pkdrawing", row: 1, column: 0, to: &table)
        let rows = table.rows.map(\.id), columns = table.columns.map(\.id)
        XCTAssertEqual(table.spokenCell(row: rows[0], column: columns[0]), "Row 1, column 1: Force")
        XCTAssertEqual(table.spokenCell(row: rows[0], column: columns[1]), "Row 1, column 2: handwriting")
        XCTAssertEqual(table.spokenCell(row: rows[1], column: columns[0]), "Row 2, column 1: Mass, handwriting")
        XCTAssertEqual(table.spokenCell(row: rows[1], column: columns[1]), "Row 2, column 2: empty")
        XCTAssertNil(table.spokenCell(row: UUID(), column: columns[0]))

        table.moveRow(rows[0], to: 1)
        XCTAssertEqual(table.spokenCell(row: rows[0], column: columns[0]), "Row 2, column 1: Force", "its place as it stands now")
    }
}
