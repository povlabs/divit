import XCTest
import PencilKit
@testable import Divit

/// Locks, groups, layers, tables and handwriting objects in a notebook's files, and the files their ink is in.
@MainActor
final class PagePartsTests: XCTestCase {
    private let paper = PageDefaults(template: .grid, paperColor: .white, pageSize: .letter)
    private let center = CGPoint(x: 200, y: 300), size = CGSize(width: 120, height: 80)
    private let future = JSONValue.object(["by": .string("a newer version"), "count": .number(3)])

    // MARK: Helpers

    private func drawing(_ strokes: Int, y: CGFloat = 20) -> PKDrawing {
        PKDrawing(strokes: (0..<strokes).map { dot(at: CGPoint(x: 20 + CGFloat($0) * 30, y: y)) })
    }

    private func makePackage(_ pages: [NotebookPage]? = nil) async throws -> NotebookPackage {
        let manifest = NotebookManifest(title: "Parts", defaults: paper, pages: pages ?? [paper.newPage()])
        let package = NotebookPackage(root: temporaryRoot(self), id: manifest.id)
        try await package.create(manifest)
        return package
    }

    /// Changes the first page, saves the notebook and reads the page again.
    @discardableResult
    private func save(_ package: NotebookPackage, _ change: (inout NotebookPage) throws -> Void) async throws -> NotebookPage {
        var manifest = try await package.readManifest().manifest
        try change(&manifest.pages[0])
        try await package.writeManifest(manifest)
        return try await package.readManifest().manifest.pages[0]
    }

    /// The pages as they are in the manifest file.
    private func pages(onDisk package: NotebookPackage) throws -> [JSONValue] {
        try XCTUnwrap(JSONValue.parse(Data(contentsOf: package.manifestURL))["pages"]?.arrayValue)
    }

    private func entries(_ key: String, in package: NotebookPackage) throws -> [JSONValue] {
        try XCTUnwrap(pages(onDisk: package).first?[key]?.arrayValue)
    }

    private func write(_ drawing: PKDrawing, in package: NotebookPackage) async throws -> String {
        let file = try await package.writeObjectInk(drawing)
        return try XCTUnwrap(file)
    }

    private func read(_ file: String?, in package: NotebookPackage) async throws -> PKDrawing? {
        let file = try XCTUnwrap(file)
        guard case .ink(let drawing) = await package.readObjectInk(file) else { return nil }
        return drawing
    }

    private func told(_ file: String, in package: NotebookPackage) async -> String {
        switch await package.readObjectInk(file) {
        case .ink(let drawing): "\(drawing.strokes.count) strokes"
        case .missing: "missing"
        case .unreadable: "unreadable"
        }
    }

    /// PencilKit rounds its points a little when it saves them.
    private func assertSame(_ drawing: PKDrawing?, _ wanted: PKDrawing, file: StaticString = #filePath, line: UInt = #line) {
        let strokes = drawing?.strokes ?? []
        XCTAssertEqual(strokes.count, wanted.strokes.count, file: file, line: line)
        for (stroke, other) in zip(strokes, wanted.strokes) {
            let points = stroke.path.map(\.location), others = other.path.map(\.location)
            XCTAssertEqual(points.count, others.count, file: file, line: line)
            for (point, place) in zip(points, others) {
                XCTAssertEqual(point.x, place.x, accuracy: 0.1, file: file, line: line)
                XCTAssertEqual(point.y, place.y, accuracy: 0.1, file: file, line: line)
            }
        }
    }

    private func assets(of package: NotebookPackage) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: package.assetsDirectory.path(percentEncoded: false)).sorted()
    }

    private func assertKept(_ entry: JSONValue, in saved: JSONValue, file: StaticString = #filePath, line: UInt = #line) {
        for (key, value) in entry.objectValue ?? [:] { XCTAssertEqual(saved[key], value, key, file: file, line: line) }
    }

    // MARK: Old notebooks

    /// Written by hand, and not as this version lays a manifest out, so any rewrite shows.
    private func makeOldNotebook() async throws -> (package: NotebookPackage, data: Data) {
        let package = try await makePackage(), page = UUID(), ink = drawing(2).dataRepresentation()
        let picture = try await package.writeAsset(Data("picture".utf8), ext: "png")
        try ink.write(to: package.inkURL(page))
        let data = Data("""
        {"schemaVersion": 2, "id": "\(package.id)", "title": "Old", "createdAt": "2026-09-28T10:00:00.000Z", "modifiedAt": "2026-09-28T10:00:00.000Z",
         "pages": [{"id": "\(page)", "background": {"kind": "template", "template": "grid"}, "paperColor": "white",
          "size": {"width": 612, "height": 792}, "ink": "ink/\(page).pkdrawing", "inkHash": "\(NotebookPackage.hash(ink))",
          "items": [{"id": "\(UUID())", "kind": "image", "file": "\(picture)", "x": 100, "y": 100, "w": 80, "h": 60, "r": 0},
                    {"id": "\(UUID())", "kind": "text", "text": "Notes", "fs": 17, "x": 200, "y": 300, "w": 120, "h": 24, "r": 0}]}],
         "recordings": [], "library": {"favorite": false}}
        """.utf8)
        try data.write(to: package.manifestURL)
        return (package, data)
    }

    func testOpeningAndClosingAnOldNotebookLeavesItsManifestAsItWas() async throws {
        let (package, data) = try await makeOldNotebook()
        let document = try await NotebookDocument.open(package.id, root: package.root)
        let strokes = await document.ink(document.pages[0].id).strokes.count
        XCTAssertEqual(strokes, 2)
        XCTAssertEqual(document.pages[0].items.count, 2)
        XCTAssertFalse(document.hasUnsavedChanges)
        let saved = await document.flush()
        XCTAssertTrue(saved)
        await document.collectGarbage()
        XCTAssertEqual(try Data(contentsOf: package.manifestURL), data)
    }

    func testAnOldPageHasNoneOfTheNewParts() async throws {
        let (package, _) = try await makeOldNotebook()
        let page = try await package.readManifest().manifest.pages[0]
        XCTAssertEqual(page.layers, [])
        XCTAssertEqual(page.items.count, 2)
        for item in page.items {
            XCTAssertFalse(item.isLocked)
            XCTAssertNil(item.group)
            XCTAssertNil(item.layer)
            XCTAssertNil(item.table)
            XCTAssertNil(item.ink)
        }
        XCTAssertEqual(page.objectFiles, page.items.compactMap(\.assetFile))
    }

    // MARK: Round trips

    func testAnObjectKeepsItsLockGroupAndLayer() async throws {
        let package = try await makePackage(), group = UUID(), layer = UUID()
        var items = [PageItem(content: .image(file: "a.png"), center: center, size: size),
                     PageItem(content: .text(TextBox(string: "Words")), center: center, size: size),
                     PageItem(ink: PageInk(file: "b.pkdrawing", size: size), center: center, size: size)]
        for index in items.indices {
            items[index].isLocked = true
            items[index].group = group
            items[index].layer = layer
        }
        let page = try await save(package) { $0.items = items }
        XCTAssertEqual(page.items.map(\.id), items.map(\.id))
        for item in page.items {
            XCTAssertTrue(item.isLocked)
            XCTAssertEqual(item.group, group)
            XCTAssertEqual(item.layer, layer)
        }

        let after = try await save(package) {
            $0.items[0].isLocked = false
            $0.items[1].group = nil
            $0.items[2].layer = nil
        }
        XCTAssertEqual(after.items.map(\.isLocked), [false, true, true])
        XCTAssertEqual(after.items.map(\.group), [group, nil, group])
        XCTAssertEqual(after.items.map(\.layer), [layer, layer, nil])
        let saved = try entries("items", in: package)
        XCTAssertNil(saved[0]["locked"])
        XCTAssertNil(saved[1]["group"])
        XCTAssertNil(saved[2]["layer"])
    }

    func testLayersComeBackInOrder() async throws {
        let package = try await makePackage(), ink = drawing(3)
        let file = try await write(ink, in: package)
        let layers = [PageLayer(name: "Sketch", isHidden: true), PageLayer(name: "Paper", isBase: true),
                      PageLayer(name: "Notes", isLocked: true, ink: file)]
        let page = try await save(package) { $0.layers = layers }
        XCTAssertEqual(page.layers.map(\.id), layers.map(\.id))
        XCTAssertEqual(page.layers.map(\.name), ["Sketch", "Paper", "Notes"])
        XCTAssertEqual(page.layers.map(\.isHidden), [true, false, false])
        XCTAssertEqual(page.layers.map(\.isBase), [false, true, false])
        XCTAssertEqual(page.layers.map(\.isLocked), [false, false, true])
        XCTAssertEqual(page.layers.map(\.ink), [nil, nil, file])
        XCTAssertEqual(page.objectFiles, [file])
        let back = try await read(page.layers[2].ink, in: package)
        assertSame(back, ink)

        let none = try await save(package) { $0.layers = [] }
        XCTAssertEqual(none.layers, [])
        XCTAssertNil(try pages(onDisk: package)[0]["layers"])
    }

    func testATableComesBackTheSame() async throws {
        let package = try await makePackage(), ink = drawing(2)
        let file = try await write(ink, in: package)
        let columns = [120, 80.5].map { PageTable.Line(length: $0) }, rows = [30, 44, 30].map { PageTable.Line(length: $0) }
        let table = PageTable(columns: columns, rows: rows, cells: [
            PageTable.Cell(row: rows[0].id, column: columns[0].id, text: "Force"),
            PageTable.Cell(row: rows[1].id, column: columns[0].id),
            PageTable.Cell(row: rows[2].id, column: columns[1].id, ink: file)
        ])
        XCTAssertEqual(table.size, CGSize(width: 200.5, height: 104))
        let item = PageItem(table: table, center: center, size: size, rotation: 0.5)
        let page = try await save(package) { $0.items = [item] }

        let saved = try XCTUnwrap(page.items.first), back = try XCTUnwrap(saved.table)
        XCTAssertEqual(saved.content, .unknown, "screens and exports pass over it")
        XCTAssertEqual(saved.size, size)
        XCTAssertEqual(back.columns.map(\.id), columns.map(\.id))
        XCTAssertEqual(back.columns.map(\.length), [120, 80.5])
        XCTAssertEqual(back.rows.map(\.id), rows.map(\.id))
        XCTAssertEqual(back.rows.map(\.length), [30, 44, 30])
        XCTAssertEqual(back.cells.map(\.row), [rows[0].id, rows[2].id], "a cell with nothing in it is left out")
        XCTAssertEqual(back.cells.map(\.column), [columns[0].id, columns[1].id])
        XCTAssertEqual(back.cells.map(\.text), ["Force", ""])
        XCTAssertEqual(back.cells.map(\.ink), [nil, file])
        XCTAssertEqual(page.objectFiles, [file])
        let drawn = try await read(back.cells[1].ink, in: package)
        assertSame(drawn, ink)
    }

    func testCellsStayWithTheirRowAndColumnAsThoseMove() async throws {
        let package = try await makePackage()
        let columns = [PageTable.Line(length: 90)], rows = (0..<3).map { _ in PageTable.Line(length: 30) }
        let cells = rows.enumerated().map { PageTable.Cell(row: $1.id, column: columns[0].id, text: "Row \($0)", ink: "\($0).pkdrawing") }
        try await save(package) {
            $0.items = [PageItem(table: PageTable(columns: columns, rows: rows, cells: cells), center: center, size: size)]
        }
        let added = PageTable.Line(length: 50)
        let page = try await save(package) {
            $0.items[0].table?.rows.reverse()
            $0.items[0].table?.columns.insert(added, at: 0)
        }
        let table = try XCTUnwrap(page.items[0].table)
        XCTAssertEqual(table.rows.map(\.id), rows.reversed().map(\.id))
        XCTAssertEqual(table.columns.map(\.id), [added.id, columns[0].id])
        for (number, row) in rows.enumerated() {
            let cell = try XCTUnwrap(table.cells.first { $0.row == row.id && $0.column == columns[0].id })
            XCTAssertEqual(cell.text, "Row \(number)")
            XCTAssertEqual(cell.ink, "\(number).pkdrawing")
        }
        XCTAssertEqual(table.cells.count, 3)
    }

    func testAHandwritingObjectComesBackAtItsSizeAndTurn() async throws {
        let package = try await makePackage(), ink = drawing(2), own = CGSize(width: 50, height: 20)
        let file = try await write(ink, in: package)
        let item = PageItem(ink: PageInk(file: file, size: own), center: center, size: CGSize(width: 100, height: 40), rotation: 0.75)
        let page = try await save(package) { $0.items = [item] }
        let saved = try XCTUnwrap(page.items.first)
        XCTAssertEqual(saved.content, .unknown, "screens and exports pass over it")
        XCTAssertEqual(saved.ink, PageInk(file: file, size: own))
        XCTAssertEqual(saved.size, CGSize(width: 100, height: 40))
        XCTAssertEqual(saved.center, center)
        XCTAssertEqual(saved.rotation, 0.75)
        XCTAssertEqual(page.objectFiles, [file])
        let back = try await read(saved.ink?.file, in: package)
        assertSame(back, ink)
    }

    // MARK: Unknown parts

    func testUnknownKeysOutliveChangesToTheKnownOnes() async throws {
        let package = try await makePackage()
        var layer = PageLayer(name: "Notes"), column = PageTable.Line(length: 90), row = PageTable.Line(length: 30)
        layer.raw["future"] = future
        column.raw["future"] = future
        row.raw["future"] = future
        var cell = PageTable.Cell(row: row.id, column: column.id, text: "Words")
        cell.raw["future"] = future
        var table = PageItem(table: PageTable(columns: [column], rows: [row], cells: [cell]), center: center, size: size)
        table.raw["future"] = future
        var ink = PageItem(ink: PageInk(file: "a.pkdrawing", size: size), center: center, size: size)
        ink.raw["future"] = future
        ink.raw["inkSize"] = .object(["width": .number(120), "height": .number(80), "future": future])
        try await save(package) {
            $0.layers = [layer]
            $0.items = [table, ink]
        }

        try await save(package) {
            $0.layers[0].name = "Sketch"
            $0.layers[0].isHidden = true
            $0.layers[0].ink = "b.pkdrawing"
            $0.items[0].table?.columns[0].length = 200
            $0.items[0].table?.rows[0].length = 60
            $0.items[0].table?.cells[0].text = ""
            $0.items[1].ink = PageInk(file: "c.pkdrawing", size: CGSize(width: 10, height: 20))
        }
        let savedLayer = try XCTUnwrap(entries("layers", in: package).first), items = try entries("items", in: package)
        XCTAssertEqual(savedLayer["name"], .string("Sketch"))
        XCTAssertEqual(savedLayer["future"], future)
        XCTAssertEqual(items[0]["future"], future)
        let savedColumn = try XCTUnwrap(items[0]["columns"]?.arrayValue?.first), savedRow = try XCTUnwrap(items[0]["rows"]?.arrayValue?.first)
        XCTAssertEqual(savedColumn["length"], .number(200))
        XCTAssertEqual(savedColumn["future"], future)
        XCTAssertEqual(savedRow["length"], .number(60))
        XCTAssertEqual(savedRow["future"], future)
        let savedCell = try XCTUnwrap(items[0]["cells"]?.arrayValue?.first, "an emptied cell stays for what a newer version put there")
        XCTAssertNil(savedCell["text"])
        XCTAssertEqual(savedCell["future"], future)
        XCTAssertEqual(items[1]["ink"], .string("c.pkdrawing"))
        XCTAssertEqual(items[1]["future"], future)
        XCTAssertEqual(items[1]["inkSize"], .object(["width": .number(10), "height": .number(20), "future": future]))
    }

    func testAnUnreadableLayerStaysAfterTheOneItFollowed() async throws {
        let package = try await makePackage()
        let layers = ["Back", "Middle", "Front"].map { PageLayer(name: $0) }
        let first = JSONValue.string("a layer from a newer version")
        let inkless = JSONValue.object(["id": .string(UUID().uuidString), "name": .string("Lost"), "ink": .number(7)])
        let nameless = JSONValue.object(["name": .string("No ID"), "ink": .string("kept.pkdrawing")])
        try await save(package) {
            $0.extra["layers"] = .array([first, layers[0].json, inkless, nameless, layers[1].json, layers[2].json])
        }
        let renamed = try await save(package) { $0.layers[2].name = "Top" }
        XCTAssertEqual(renamed.layers.map(\.name), ["Back", "Middle", "Top"])
        XCTAssertEqual(renamed.objectFiles, ["kept.pkdrawing"])
        var saved = try entries("layers", in: package)
        XCTAssertEqual(saved.count, 6)
        XCTAssertEqual(Array(saved[0...4]), [first, layers[0].json, inkless, nameless, layers[1].json])

        try await save(package) {
            let order = $0.layers
            $0.layers = [order[1], order[2], order[0]]
        }
        saved = try entries("layers", in: package)
        XCTAssertEqual(saved.map { $0["id"]?.uuidValue }, [nil, layers[1].id, layers[2].id, layers[0].id, inkless["id"]?.uuidValue, nil])

        try await save(package) { $0.layers.removeAll() }
        XCTAssertEqual(try entries("layers", in: package), [first, inkless, nameless])
    }

    func testATableIsNeverHalfRead() async throws {
        let package = try await makePackage()
        let column = PageTable.Line(length: 90), row = PageTable.Line(length: 30)
        let good = PageTable.Cell(row: row.id, column: column.id, text: "Words")
        let bad = JSONValue.object(["row": .string(row.id.uuidString), "column": .string(column.id.uuidString), "text": .string("Lost"), "ink": .bool(true)])
        let odd = JSONValue.object(["column": .string(column.id.uuidString), "ink": .string("cell.pkdrawing")])
        var first = PageItem(table: PageTable(columns: [column], rows: [row]), center: center, size: size)
        first.raw["cells"] = .array([bad, good.json, odd])
        var second = PageItem(table: PageTable(columns: [column], rows: [row], cells: [PageTable.Cell(row: row.id, column: column.id, ink: "row.pkdrawing")]),
                              center: center, size: size)
        second.raw["rows"] = .array([row.json, .object(["id": .string(UUID().uuidString), "length": .string("tall")])])
        try await save(package) { $0.items = [first, second] }
        let before = try entries("items", in: package)[1]

        let page = try await save(package) {
            $0.items[0].table?.cells[0].text = "New words"
            $0.items[1].table = PageTable(columns: [], rows: [])
            $0.items.append(PageItem(content: .sticker("star"), center: center, size: size))
        }
        XCTAssertEqual(page.items[0].table?.cells.map(\.text), ["New words"])
        XCTAssertNil(page.items[1].table)
        XCTAssertEqual(page.items[1].content, .unknown)
        XCTAssertEqual(page.objectFiles, ["cell.pkdrawing", "row.pkdrawing"], "ink named by what can't be read is still named")
        let saved = try entries("items", in: package), cells = try XCTUnwrap(saved[0]["cells"]?.arrayValue)
        XCTAssertEqual(cells.count, 3)
        XCTAssertTrue(cells.contains(bad))
        XCTAssertTrue(cells.contains(odd))
        XCTAssertEqual(saved[1], before)
    }

    // MARK: Object ink

    func testLostInkIsToldApartFromNoInk() async throws {
        let package = try await makePackage(), damaged = Data("not a drawing".utf8)
        let column = PageTable.Line(length: 90), row = PageTable.Line(length: 30)
        for isThere in [false, true] {
            var files: [String] = []
            for _ in 0..<3 {
                let file = try await package.writeAsset(damaged, ext: "pkdrawing")
                if !isThere { try FileManager.default.removeItem(at: package.assetURL(file)) }
                files.append(file)
            }
            let page = try await save(package) {
                $0.layers = [PageLayer(ink: files[0])]
                $0.items = [PageItem(table: PageTable(columns: [column], rows: [row], cells: [PageTable.Cell(row: row.id, column: column.id, ink: files[1])]),
                                     center: center, size: size),
                            PageItem(ink: PageInk(file: files[2], size: size), center: center, size: size)]
            }
            let named = [page.layers[0].ink, page.items[0].table?.cells[0].ink, page.items[1].ink?.file]
            XCTAssertEqual(named, files)
            for file in files {
                let answer = await told(file, in: package)
                XCTAssertEqual(answer, isThere ? "unreadable" : "missing")
                if isThere { XCTAssertEqual(try Data(contentsOf: package.assetURL(file)), damaged) }
            }
        }
        XCTAssertEqual(try assets(of: package).count, 3, "nothing is set aside or added")
    }

    func testInkOutsideTheAssetsIsMissing() async throws {
        let package = try await makePackage(), page = UUID()
        try drawing(1).dataRepresentation().write(to: package.inkURL(page))
        try FileManager.default.createDirectory(at: package.assetURL("folder"), withIntermediateDirectories: true)
        try drawing(1).dataRepresentation().write(to: package.assetURL("folder").appending(path: "a.pkdrawing"))
        try FileManager.default.createSymbolicLink(at: package.assetURL("link.pkdrawing"), withDestinationURL: package.inkURL(page))
        for name in ["../ink/\(page.uuidString).pkdrawing", package.inkURL(page).path(percentEncoded: false), "folder/a.pkdrawing", "folder",
                     "link.pkdrawing", "..", ".", ""] {
            let answer = await told(name, in: package)
            XCTAssertEqual(answer, "missing", name)
        }
    }

    func testChangedInkGetsAFileOfItsOwn() async throws {
        let package = try await makePackage()
        let first = try await write(drawing(1), in: package), data = try Data(contentsOf: package.assetURL(first))
        let second = try await write(drawing(2), in: package)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: package.assetURL(first)), data)
        let strokes = try await read(second, in: package)?.strokes.count
        XCTAssertEqual(strokes, 2)

        let none = try await package.writeObjectInk(PKDrawing())
        XCTAssertNil(none)
        XCTAssertEqual(try assets(of: package), [first, second].sorted())
    }

    // MARK: What was there before

    /// Uses only what an older version has, with the new parts as it sees them.
    func testAnOlderVersionsEditsKeepEveryNewPart() async throws {
        var page = paper.newPage()
        let layer = UUID().uuidString, column = UUID().uuidString, row = UUID().uuidString
        func placed(_ parts: [String: JSONValue]) -> JSONValue {
            var object = parts
            for (key, number) in ["x": 200.0, "y": 300, "w": 120, "h": 80, "r": 0] { object[key] = .number(number) }
            object["id"] = .string(UUID().uuidString)
            object["locked"] = .bool(true)
            object["group"] = .string(UUID().uuidString)
            object["layer"] = .string(layer)
            return .object(object)
        }
        let layers = JSONValue.array([.object(["id": .string(layer), "name": .string("Notes"), "ink": .string("layer.pkdrawing")])])
        let objects = [
            placed(["kind": .string("table"), "columns": .array([.object(["id": .string(column), "length": .number(90)])]),
                    "rows": .array([.object(["id": .string(row), "length": .number(30)])]),
                    "cells": .array([.object(["row": .string(row), "column": .string(column), "ink": .string("cell.pkdrawing")])])]),
            placed(["kind": .string("ink"), "ink": .string("object.pkdrawing"), "inkSize": .object(["width": .number(60), "height": .number(40)])])
        ]
        page.extra["layers"] = layers
        page.extra["items"] = .array(objects)
        let package = try await makePackage([page, paper.newPage()])
        let document = try await NotebookDocument.open(package.id, root: package.root)
        document.updateItems(onPage: page.id, actionName: "Add Sticker") {
            $0.append(PageItem(content: .sticker("star"), center: CGPoint(x: 50, y: 50), size: CGSize(width: 40, height: 40)))
        }
        let copy = await document.duplicatePage(at: 0)
        XCTAssertEqual(copy, 1)
        document.movePage(from: 0, to: 2)
        let saved = await document.flush()
        XCTAssertTrue(saved)

        let holding = try pages(onDisk: package).filter { $0["layers"] != nil }
        XCTAssertEqual(holding.count, 2)
        for page in holding {
            XCTAssertEqual(page["layers"], layers)
            let items = try XCTUnwrap(page["items"]?.arrayValue)
            XCTAssertEqual(items.count, 3)
            for (object, item) in zip(objects, items) { assertKept(object, in: item) }
        }
    }

    func testTidyingKeepsNamedInkAndHistoryBringsBackTheRest() async throws {
        let page = paper.newPage(), now = Date.now
        let package = NotebookPackage(root: temporaryRoot(self), id: UUID())
        let old = Data("old ink".utf8), new = Data("new ink".utf8)
        func manifest(naming file: String) -> NotebookManifest {
            var layered = page
            layered.extra["layers"] = .array([.object(["id": .string(UUID().uuidString), "ink": .string(file)])])
            return NotebookManifest(id: package.id, title: "Layers", createdAt: now, defaults: paper, pages: [layered])
        }
        let oldFile = try await package.writeAsset(old, ext: "pkdrawing"), first = manifest(naming: oldFile)
        try await package.create(first)
        await package.collectGarbage(keeping: first)
        XCTAssertEqual(try Data(contentsOf: package.assetURL(oldFile)), old)

        let newFile = try await package.writeAsset(new, ext: "pkdrawing"), second = manifest(naming: newFile)
        _ = try await package.write(SaveSnapshot(manifest: second, ink: [:], takenAt: now))
        await package.collectGarbage(keeping: second)
        XCTAssertEqual(try assets(of: package), [newFile], "only the ink no layer names is gone")

        let history = NotebookHistory(root: package.root, id: package.id)
        let version = try XCTUnwrap(history.versions().first)
        let restored = try await history.restore(history.contents(of: version.id), at: now.addingTimeInterval(60))
        XCTAssertEqual(restored.pages[0].extra["layers"], first.pages[0].extra["layers"])
        XCTAssertEqual(try Data(contentsOf: package.assetURL(oldFile)), old)
    }
}
