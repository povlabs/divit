import XCTest
import PencilKit
@testable import Divit

/// Changing a table: its rows, columns and cells, with undo, and what is left in the notebook's files.
@MainActor
final class TableEditTests: XCTestCase {
    private let paper = PageDefaults(template: .grid, paperColor: .white, pageSize: .letter)
    private let center = CGPoint(x: 200, y: 300)
    private let future = JSONValue.object(["by": .string("a newer version")])
    private let long = "A good many words that have to wrap onto several lines before they all fit"

    // MARK: Helpers

    /// Three rows of two columns, with words in every cell.
    private func makeTable() -> PageTable {
        let columns = [120, 80].map { PageTable.Line(length: $0) }, rows = [30, 44, 36].map { PageTable.Line(length: $0) }
        var cells: [PageTable.Cell] = []
        for (r, row) in rows.enumerated() {
            for (c, column) in columns.enumerated() { cells.append(PageTable.Cell(row: row.id, column: column.id, text: "\(r)-\(c)")) }
        }
        return PageTable(columns: columns, rows: rows, cells: cells)
    }

    private func item(_ table: PageTable, scale: CGFloat = 1, rotation: CGFloat = 0) -> PageItem {
        PageItem(table: table, center: center, size: CGSize(width: table.size.width * scale, height: table.size.height * scale), rotation: rotation)
    }

    private func makePackage() async throws -> NotebookPackage {
        let manifest = NotebookManifest(title: "Tables", defaults: paper, pages: [paper.newPage()])
        let package = NotebookPackage(root: temporaryRoot(self), id: manifest.id)
        try await package.create(manifest)
        return package
    }

    /// The notebook opened with the items on its page. Each step is then its own, made with `step`.
    private func open(_ package: NotebookPackage, with items: [PageItem]) async throws -> NotebookDocument {
        var manifest = try await package.readManifest().manifest
        manifest.pages[0].items = items
        try await package.writeManifest(manifest)
        let document = try await NotebookDocument.open(package.id, root: package.root)
        document.undoManager.groupsByEvent = false
        return document
    }

    private func step(_ document: NotebookDocument, _ change: () -> Void) {
        document.undoManager.beginUndoGrouping()
        change()
        document.undoManager.endUndoGrouping()
    }

    private func edit(_ document: NotebookDocument, _ change: (inout PageTable) -> Void) {
        let page = document.pages[0]
        step(document) { document.updateTable(page.items[0].id, onPage: page.id, actionName: "Edit Table", change) }
    }

    private func table(in document: NotebookDocument, at index: Int = 0) throws -> PageTable {
        try XCTUnwrap(document.pages[0].items[index].table)
    }

    private func savedItem(in package: NotebookPackage) throws -> JSONValue {
        let pages = try JSONValue.parse(Data(contentsOf: package.manifestURL))["pages"]?.arrayValue
        return try XCTUnwrap(pages?.first?["items"]?.arrayValue?.first)
    }

    private func write(_ drawing: PKDrawing, in package: NotebookPackage) async throws -> String {
        let file = try await package.writeObjectInk(drawing)
        return try XCTUnwrap(file)
    }

    private func strokes(_ file: String?, in package: NotebookPackage) async throws -> Int? {
        let file = try XCTUnwrap(file)
        guard case .ink(let drawing) = await package.readObjectInk(file) else { return nil }
        return drawing.strokes.count
    }

    private func drawing(_ strokes: Int, y: CGFloat = 15) -> PKDrawing {
        PKDrawing(strokes: (0..<strokes).map { dot(at: CGPoint(x: 20 + CGFloat($0) * 30, y: y)) })
    }

    private func corner(_ item: PageItem) -> CGPoint { CGPoint.zero.applying(item.placement) }

    private func height(_ text: String, width: CGFloat) -> CGFloat { TextBox(string: text).height(width: width) }

    // MARK: Removing

    func testARemovedRowOrColumnLeavesNoCellInTheFile() async throws {
        for removesRow in [true, false] {
            let package = try await makePackage(), made = makeTable(), row = made.rows[1].id, column = made.columns[1].id
            func unreadable(row: UUID, column: UUID) -> JSONValue {
                .object(["row": .string(row.uuidString), "column": .string(column.uuidString), "ink": .bool(true)])
            }
            let gone = removesRow ? unreadable(row: row, column: made.columns[0].id) : unreadable(row: made.rows[0].id, column: column)
            let kept = unreadable(row: made.rows[0].id, column: made.columns[0].id), nameless = JSONValue.string("a cell from a newer version")
            var placed = item(made)
            placed.raw["cells"] = .array([gone, kept, nameless] + made.cells.map(\.json))
            let document = try await open(package, with: [placed])
            edit(document) { XCTAssertTrue(removesRow ? $0.removeRow(row) : $0.removeColumn(column)) }
            let saved = await document.flush()
            XCTAssertTrue(saved)

            let left = made.cells.filter { removesRow ? $0.row != row : $0.column != column }
            XCTAssertEqual(try savedItem(in: package)["cells"]?.arrayValue, [kept, nameless] + left.map(\.json))
            XCTAssertEqual(try savedItem(in: package)[removesRow ? "rows" : "columns"]?.arrayValue?.count, removesRow ? 2 : 1)
        }
    }

    func testRemovingARowOrColumnIsUndoneAndRedone() async throws {
        for removesRow in [true, false] {
            let package = try await makePackage()
            let file = try await write(drawing(2), in: package)
            var made = makeTable()
            let row = made.rows[1].id, column = made.columns[1].id
            made.setInk(file, bottom: 20, row: row, column: column)
            let document = try await open(package, with: [item(made, scale: 1.5, rotation: 0.4)]), before = document.pages[0].items
            edit(document) { XCTAssertTrue(removesRow ? $0.removeRow(row) : $0.removeColumn(column)) }
            let removed = document.pages[0].items
            XCTAssertNil(try table(in: document).cell(row: row, column: column))

            document.undoManager.undo()
            XCTAssertEqual(document.pages[0].items, before)
            let cell = try XCTUnwrap(table(in: document).cell(row: row, column: column))
            XCTAssertEqual(cell.text, "1-1")
            let count = try await strokes(cell.ink, in: package)
            XCTAssertEqual(count, 2)

            document.undoManager.redo()
            XCTAssertEqual(document.pages[0].items, removed)
        }
    }

    func testTidyingTakesTheInkOfARemovedRow() async throws {
        let package = try await makePackage()
        let goes = try await write(drawing(1), in: package), stays = try await write(drawing(2), in: package)
        var made = makeTable()
        made.setInk(goes, bottom: 20, row: made.rows[0].id, column: made.columns[0].id)
        made.setInk(stays, bottom: 20, row: made.rows[1].id, column: made.columns[0].id)
        let document = try await open(package, with: [item(made)])
        edit(document) { $0.removeRow(made.rows[0].id) }
        let saved = await document.flush()
        XCTAssertTrue(saved)
        await document.collectGarbage()
        XCTAssertEqual(document.pages[0].objectFiles, [stays])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: package.assetsDirectory.path(percentEncoded: false)), [stays])
    }

    func testTheLastRowAndColumnStay() {
        let row = PageTable.Line(length: 30), column = PageTable.Line(length: 90)
        let only = PageTable(columns: [column], rows: [row], cells: [PageTable.Cell(row: row.id, column: column.id, text: "Words")])
        var table = only
        XCTAssertFalse(table.removeRow(row.id))
        XCTAssertFalse(table.removeColumn(column.id))
        XCTAssertEqual(table, only)

        let placed = item(only)
        var changed = placed
        changed.updateTable { $0.rows = [] }
        XCTAssertEqual(changed, placed, "nor can any other change leave a table with no height")

        var several = makeTable()
        let before = several
        XCTAssertFalse(several.removeRow(UUID()))
        XCTAssertEqual(several, before)
    }

    // MARK: Places and sizes

    func testRowsAndColumnsStandWhereTheyAreAskedTo() {
        let made = makeTable(), rows = made.rows.map(\.id), columns = made.columns.map(\.id)
        var table = made
        let first = table.insertRow(at: -3, height: 50), middle = table.insertRow(at: 2, height: 50), last = table.insertRow(at: 99, height: 1)
        XCTAssertEqual(table.rows.map(\.id), [first, rows[0], middle, rows[1], rows[2], last])
        XCTAssertEqual(table.rows[0].length, 50)
        XCTAssertEqual(table.rows[5].length, PageTable.minimumRowHeight)
        let column = table.insertColumn(at: 1, width: 70)
        XCTAssertEqual(table.columns.map(\.id), [columns[0], column, columns[1]])

        table.moveRow(rows[0], to: 3)
        XCTAssertEqual(table.rows.map(\.id), [first, middle, rows[1], rows[0], rows[2], last])
        table.moveRow(rows[2], to: 0)
        XCTAssertEqual(table.rows.map(\.id), [rows[2], first, middle, rows[1], rows[0], last])
        table.moveColumn(columns[0], to: 99)
        XCTAssertEqual(table.columns.map(\.id), [column, columns[1], columns[0]])
        XCTAssertEqual(table.cells, made.cells)
    }

    func testTheTableKeepsItsCornerAndScale() throws {
        let changes: [(inout PageTable) -> Void] = [
            { $0.insertRow(at: 0, height: 60) }, { $0.insertColumn(at: 1, width: 90) },
            { $0.removeRow($0.rows[0].id) }, { $0.removeColumn($0.columns[1].id) },
            { $0.resizeRow($0.rows[2].id, to: 100) }, { $0.resizeColumn($0.columns[0].id, to: 200) }
        ]
        for (number, change) in changes.enumerated() {
            for rotation in [0, 0.7] as [CGFloat] {
                let before = item(makeTable(), scale: 1.5, rotation: rotation)
                var after = before
                after.updateTable(change)
                let size = try XCTUnwrap(after.table).size
                XCTAssertNotEqual(after.size, before.size, "change \(number)")
                XCTAssertEqual(after.size.width, size.width * 1.5, accuracy: 0.001, "change \(number)")
                XCTAssertEqual(after.size.height, size.height * 1.5, accuracy: 0.001, "change \(number)")
                XCTAssertEqual(corner(after).x, corner(before).x, accuracy: 0.001, "change \(number)")
                XCTAssertEqual(corner(after).y, corner(before).y, accuracy: 0.001, "change \(number)")
                XCTAssertEqual(after.rotation, rotation)
            }
        }
    }

    func testResizingStopsAtTheSmallestSizeAndAtTheWords() {
        let row = PageTable.Line(length: 200), bare = PageTable.Line(length: 60), column = PageTable.Line(length: 90)
        var table = PageTable(columns: [column], rows: [row, bare], cells: [PageTable.Cell(row: row.id, column: column.id, text: long)])
        table.resizeRow(row.id, to: 1)
        table.resizeRow(bare.id, to: 1)
        XCTAssertEqual(table.rows.map(\.length), [height(long, width: 90), PageTable.minimumRowHeight])
        table.resizeColumn(column.id, to: -5)
        XCTAssertEqual(table.columns[0].length, PageTable.minimumColumnWidth)
    }

    func testRowsGrowForTheirWordsAndNeverShrinkByThemselves() {
        let rows = [30, 30].map { PageTable.Line(length: $0) }, column = PageTable.Line(length: 200)
        var table = PageTable(columns: [column], rows: rows, cells: [PageTable.Cell(row: rows[1].id, column: column.id, text: "Short")])
        table.setText(long, row: rows[0].id, column: column.id)
        let wide = height(long, width: 200), narrow = height(long, width: 80)
        XCTAssertGreaterThan(wide, 30)
        XCTAssertGreaterThan(narrow, wide)
        XCTAssertEqual(table.rows.map(\.length), [wide, 30])
        table.resizeColumn(column.id, to: 80)
        XCTAssertEqual(table.rows.map(\.length), [narrow, 30])
        table.resizeColumn(column.id, to: 200)
        table.setText("", row: rows[0].id, column: column.id)
        XCTAssertEqual(table.rows.map(\.length), [narrow, 30])
        XCTAssertNil(table.cell(row: rows[0].id, column: column.id), "a cell with nothing in it is left out")
    }

    // MARK: Undo

    func testNewInkMakesItsRowGrowAndOneUndoTakesItBack() async throws {
        let package = try await makePackage()
        let old = try await write(drawing(1), in: package)
        var made = makeTable()
        let row = made.rows[0].id, column = made.columns[0].id
        made.setInk(old, bottom: 20, row: row, column: column)
        let document = try await open(package, with: [item(made)]), before = document.pages[0].items, page = document.pages[0].id
        document.undoManager.groupsByEvent = true
        let ink = drawing(3, y: 90)
        try await document.setCellInk(ink, row: row, column: column, ofTable: before[0].id, onPage: page, actionName: "Ink")
        let after = try table(in: document), file = after.cell(row: row, column: column)?.ink
        XCTAssertEqual(after.rows[0].length, ink.bounds.maxY)
        XCTAssertNotEqual(file, old)
        var count = try await strokes(file, in: package)
        XCTAssertEqual(count, 3)

        document.undoManager.undo()
        XCTAssertEqual(document.pages[0].items, before)
        count = try await strokes(old, in: package)
        XCTAssertEqual(count, 1)
    }

    func testAnEmptyDrawingTakesTheInkOutAndAGoneRowChangesNothing() async throws {
        let package = try await makePackage()
        let old = try await write(drawing(1), in: package)
        var made = makeTable()
        let row = made.rows[0].id, column = made.columns[0].id
        made.setInk(old, bottom: 20, row: row, column: column)
        let document = try await open(package, with: [item(made)]), before = document.pages[0].items, page = document.pages[0].id
        document.undoManager.groupsByEvent = true
        try await document.setCellInk(drawing(1), row: UUID(), column: column, ofTable: before[0].id, onPage: page, actionName: "Ink")
        XCTAssertEqual(document.pages[0].items, before)
        XCTAssertFalse(document.undoManager.canUndo)

        try await document.setCellInk(PKDrawing(), row: row, column: column, ofTable: before[0].id, onPage: page, actionName: "Ink")
        let cell = try XCTUnwrap(table(in: document).cell(row: row, column: column))
        XCTAssertNil(cell.ink)
        XCTAssertEqual(cell.text, "0-0")
    }

    func testEveryChangeIsOneUndoStep() async throws {
        let made = makeTable(), rows = made.rows.map(\.id), columns = made.columns.map(\.id), words = long
        let document = try await open(makePackage(), with: [item(made, scale: 1.3, rotation: 0.3)]), before = document.pages[0].items
        let changes: [(inout PageTable) -> Void] = [
            { $0.insertRow(at: 1, height: 40) }, { $0.insertColumn(at: 1, width: 60) },
            { $0.moveRow(rows[0], to: 2) }, { $0.moveColumn(columns[0], to: 1) },
            { $0.resizeRow(rows[0], to: 90) }, { $0.resizeColumn(columns[0], to: 50) },
            { $0.setText(words, row: rows[0], column: columns[1]) }
        ]
        for (number, change) in changes.enumerated() {
            edit(document, change)
            XCTAssertNotEqual(document.pages[0].items, before, "change \(number)")
            document.undoManager.undo()
            XCTAssertEqual(document.pages[0].items, before, "change \(number)")
            XCTAssertFalse(document.undoManager.canUndo, "change \(number)")
        }
    }

    // MARK: The whole table

    func testACopyHasItsOwnCellsAndUndoTakesItAway() async throws {
        let package = try await makePackage()
        let file = try await write(drawing(2), in: package)
        var made = makeTable()
        let row = made.rows[0].id, column = made.columns[0].id, group = UUID()
        made.setInk(file, bottom: 20, row: row, column: column)
        var placed = item(made)
        placed.group = group
        let document = try await open(package, with: [placed]), before = document.pages[0].items, page = document.pages[0].id
        var copy: UUID?
        step(document) { copy = document.duplicateItem(placed.id, onPage: page) }
        let id = try XCTUnwrap(copy)
        XCTAssertEqual(document.pages[0].items.map(\.id), [placed.id, id])
        XCTAssertEqual(try table(in: document, at: 1), try table(in: document))
        XCTAssertNotNil(document.pages[0].items[1].group)
        XCTAssertNotEqual(document.pages[0].items[1].group, group, "a copy doesn't join the group it came from")

        step(document) { document.updateTable(id, onPage: page, actionName: "Edit") { $0.setText("New", row: row, column: column) } }
        XCTAssertEqual(try table(in: document, at: 1).cell(row: row, column: column)?.text, "New")
        XCTAssertEqual(document.pages[0].items[0], before[0])
        document.undoManager.undo()
        document.undoManager.undo()
        XCTAssertEqual(document.pages[0].items, before)
        XCTAssertNil(document.duplicateItem(UUID(), onPage: page))
    }

    func testMovingAndDeletingATableTakesItsCellsAndIsUndone() async throws {
        let package = try await makePackage()
        let file = try await write(drawing(2), in: package)
        var made = makeTable()
        made.setInk(file, bottom: 20, row: made.rows[0].id, column: made.columns[0].id)
        let document = try await open(package, with: [item(made)]), before = document.pages[0].items, page = document.pages[0].id
        step(document) { document.updateItems(onPage: page, actionName: "Move") { $0[0].center = CGPoint(x: 400, y: 500) } }
        XCTAssertEqual(document.pages[0].items[0].center, CGPoint(x: 400, y: 500))
        XCTAssertEqual(try table(in: document), before[0].table)
        document.undoManager.undo()
        XCTAssertEqual(document.pages[0].items, before)

        step(document) { document.updateItems(onPage: page, actionName: "Delete") { $0.removeAll() } }
        XCTAssertEqual(document.pages[0].objectFiles, [])
        document.undoManager.undo()
        XCTAssertEqual(document.pages[0].items, before)
        let count = try await strokes(file, in: package)
        XCTAssertEqual(count, 2)
    }

    func testEditsKeepTheLockTheGroupTheLayerAndUnknownKeys() async throws {
        let package = try await makePackage(), group = UUID(), layer = UUID()
        var made = makeTable()
        made.rows[1].raw["future"] = future
        made.columns[0].raw["future"] = future
        made.cells[2].raw["future"] = future
        let gone = made.rows[0].id, row = made.rows[1].id, column = made.columns[0].id
        var placed = item(made)
        placed.isLocked = true
        placed.group = group
        placed.layer = layer
        placed.raw["future"] = future
        let document = try await open(package, with: [placed])
        edit(document) { $0.removeRow(gone) }
        edit(document) { $0.setText("", row: row, column: column) }
        let saved = await document.flush()
        XCTAssertTrue(saved)

        let entry = try savedItem(in: package)
        XCTAssertEqual(entry["locked"], .bool(true))
        XCTAssertEqual(entry["group"], .string(group.uuidString))
        XCTAssertEqual(entry["layer"], .string(layer.uuidString))
        XCTAssertEqual(entry["future"], future)
        XCTAssertEqual(entry["rows"]?.arrayValue?.first?["future"], future)
        XCTAssertEqual(entry["columns"]?.arrayValue?.first?["future"], future)
        let cell = try XCTUnwrap(entry["cells"]?.arrayValue?.first { $0["row"]?.uuidValue == row && $0["column"]?.uuidValue == column })
        XCTAssertEqual(cell["future"], future)
        XCTAssertNil(cell["text"])
    }
}
