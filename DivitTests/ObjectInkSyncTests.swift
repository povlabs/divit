import XCTest
import PencilKit
@testable import Divit

/// The ink of layers, table cells and handwriting objects between two devices and the synced copy, played out with three folders.
final class ObjectInkSyncTests: XCTestCase {
    /// The three places object ink belongs to.
    private enum Part: String, CaseIterable {
        case layer, cell, handwriting

        /// How much is written in it at first, so none is taken for another.
        var strokes: Int {
            switch self {
            case .layer: 2
            case .cell: 1
            case .handwriting: 3
            }
        }

        /// Gives the page's part this ink, and makes the part first if the page has none.
        func put(_ file: String, on page: inout NotebookPage) {
            let center = CGPoint(x: 200, y: 300), size = CGSize(width: 120, height: 80)
            switch self {
            case .layer:
                if page.layers.isEmpty { page.layers = [PageLayer(name: "Paper", isBase: true), PageLayer(name: "Notes")] }
                page.layers[1].ink = file
            case .cell:
                if let index = page.items.firstIndex(where: { $0.table != nil }) {
                    page.items[index].table?.cells[1].ink = file
                } else {
                    let columns = [PageTable.Line(length: 60), PageTable.Line(length: 60)], row = PageTable.Line(length: 80)
                    let cells = [PageTable.Cell(row: row.id, column: columns[0].id, text: "Force"),
                                 PageTable.Cell(row: row.id, column: columns[1].id, ink: file)]
                    page.items.append(PageItem(table: PageTable(columns: columns, rows: [row], cells: cells), center: center, size: size))
                }
            case .handwriting:
                page.items.removeAll { $0.ink != nil }
                page.items.append(PageItem(ink: PageInk(file: file, size: size), center: center, size: size))
            }
        }

        func file(on page: NotebookPage) -> String? {
            switch self {
            case .layer: page.layers.last?.ink
            case .cell: page.items.compactMap(\.table).first?.cells.last?.ink
            case .handwriting: page.items.compactMap(\.ink).first?.file
            }
        }
    }

    private let paper = PageDefaults(template: .grid, paperColor: .white, pageSize: .letter)
    private var cloud: CloudFolder!
    private var a: StorageRoot!
    private var b: StorageRoot!

    override func setUp() {
        super.setUp()
        a = temporaryRoot(self)
        b = temporaryRoot(self)
        cloud = CloudFolder(url: temporaryRoot(self).url)
    }

    // MARK: Helpers

    private nonisolated(nonsending) func makeNotebook(on root: StorageRoot) async throws -> UUID {
        let manifest = NotebookManifest(title: "Notes", defaults: paper, pages: [paper.newPage()])
        try await NotebookPackage(root: root, id: manifest.id).create(manifest)
        return manifest.id
    }

    /// Writes ink for a part of the first page and saves the notebook, dated later. Returns where the file lies in a package.
    @discardableResult
    private nonisolated(nonsending) func write(_ part: Part, strokes: Int? = nil, in id: UUID, on root: StorageRoot, after seconds: TimeInterval) async throws -> String {
        let package = NotebookPackage(root: root, id: id)
        let drawing = PKDrawing(strokes: (0..<(strokes ?? part.strokes)).map { dot(at: CGPoint(x: 20 + CGFloat($0) * 30, y: 20)) })
        let written = try await package.writeObjectInk(drawing)
        let file = try XCTUnwrap(written)
        var manifest = try await package.readManifest().manifest
        part.put(file, on: &manifest.pages[0])
        manifest.modifiedAt = manifest.modifiedAt.addingTimeInterval(seconds)
        try await package.writeManifest(manifest)
        return "assets/\(file)"
    }

    /// An edit that touches none of the parts, as a version that doesn't know them makes it.
    private nonisolated(nonsending) func rename(_ id: UUID, to title: String, on root: StorageRoot, after seconds: TimeInterval) async throws {
        let package = NotebookPackage(root: root, id: id)
        var manifest = try await package.readManifest().manifest
        manifest.title = title
        manifest.modifiedAt = manifest.modifiedAt.addingTimeInterval(seconds)
        try await package.writeManifest(manifest)
    }

    /// What a part's ink reads as: how many strokes, "missing", "unreadable", or "none" when the page names no such ink.
    private nonisolated(nonsending) func told(_ part: Part, in id: UUID, on root: StorageRoot) async throws -> String {
        let package = NotebookPackage(root: root, id: id)
        let page = try await package.readManifest().manifest.pages[0]
        guard let file = part.file(on: page) else { return "none" }
        switch await package.readObjectInk(file) {
        case .ink(let drawing): return "\(drawing.strokes.count)"
        case .missing: return "missing"
        case .unreadable: return "unreadable"
        }
    }

    private nonisolated(nonsending) func told(in id: UUID, on root: StorageRoot) async throws -> [String] {
        var result: [String] = []
        for part in Part.allCases { result.append(try await told(part, in: id, on: root)) }
        return result
    }

    @discardableResult
    private nonisolated(nonsending) func sync(_ root: StorageRoot, at now: Date = .now) async throws -> SyncReport {
        try await LibrarySync.run(root: root, cloud: cloud, now: now, take: { _ in true })
    }

    private func has(_ file: String, in package: URL) -> Bool {
        FileManager.default.fileExists(atPath: package.appending(path: file).path(percentEncoded: false))
    }

    private func remove(_ file: String, from package: URL) throws {
        try FileManager.default.removeItem(at: package.appending(path: file))
    }

    // MARK: Tests

    func testEveryPartArrivesWithItsInk() async throws {
        let id = try await makeNotebook(on: a)
        for part in Part.allCases { try await write(part, in: id, on: a, after: 60) }
        try await sync(a)
        let report = try await sync(b)
        XCTAssertEqual(report.pulled, [id])

        let sent = try await NotebookPackage(root: a, id: id).readManifest().manifest.pages[0]
        let arrived = try await NotebookPackage(root: b, id: id).readManifest().manifest.pages[0]
        XCTAssertEqual(arrived.layers, sent.layers)
        XCTAssertEqual(arrived.items, sent.items)
        XCTAssertEqual(arrived.items.compactMap(\.table).first?.cells.first?.text, "Force")
        let ink = try await told(in: id, on: b)
        XCTAssertEqual(ink, ["2", "1", "3"])
        let quiet = try await sync(b)
        XCTAssertEqual(quiet, SyncReport())
    }

    func testANotebookWaitsForInkThatIsBehindIt() async throws {
        for part in Part.allCases {
            let title = part.rawValue, id = try await makeNotebook(on: a)
            try await sync(a)
            try await sync(b)
            let file = try await write(part, in: id, on: a, after: 60)
            try await sync(a)
            let behind = cloud.package(id).appending(path: file), contents = try Data(contentsOf: behind)
            try FileManager.default.removeItem(at: behind)

            let early = try await sync(b)
            XCTAssertEqual(early.waiting, [id], title)
            XCTAssertEqual(early.pulled, [], title)
            let kept = try await told(part, in: id, on: b)
            XCTAssertEqual(kept, "none", "\(title): B keeps what it had")

            try contents.write(to: behind)
            let later = try await sync(b)
            XCTAssertEqual(later.pulled, [id], title)
            XCTAssertEqual(later.waiting, [], title)
            let arrived = try await told(part, in: id, on: b)
            XCTAssertEqual(arrived, "\(part.strokes)", "\(title): the notebook comes whole")
        }
    }

    func testInkThatIsNowhereHoldsANotebookBackForADayAndIsTakenIfItTurnsUp() async throws {
        let day = LibrarySync.itemPatience
        for part in Part.allCases {
            let title = part.rawValue, id = try await makeNotebook(on: a)
            let file = try await write(part, in: id, on: a, after: 60)
            try await sync(a)
            let contents = try Data(contentsOf: cloud.package(id).appending(path: file))
            for package in [a.package(id), cloud.package(id)] { try remove(file, from: package) }

            let start = Date.now
            let first = try await sync(b, at: start)
            XCTAssertEqual(first.waiting, [id], title)
            let almost = try await sync(b, at: start.addingTimeInterval(day - 60))
            XCTAssertEqual(almost.waiting, [id], "\(title): it is waited for the whole day")
            let after = try await sync(b, at: start.addingTimeInterval(day + 60))
            XCTAssertEqual(after.pulled, [id], "\(title): then the notebook comes without it")
            let without = try await told(part, in: id, on: b)
            XCTAssertEqual(without, "missing", "\(title): and its ink isn't taken for an empty drawing")
            XCTAssertTrue(SyncState.read(b).itemless.contains(id), title)

            try contents.write(to: cloud.package(id).appending(path: file))
            let found = try await sync(b, at: start.addingTimeInterval(day + 120))
            XCTAssertEqual(found.pulled, [id], "\(title): it is taken as soon as it is there")
            let whole = try await told(part, in: id, on: b)
            XCTAssertEqual(whole, "\(part.strokes)", title)
            XCTAssertFalse(SyncState.read(b).itemless.contains(id), title)
        }
    }

    func testInkAnOlderVersionSentBackWithoutIsKeptWhereItStillIsAndPutBack() async throws {
        for part in Part.allCases {
            let title = part.rawValue, id = try await makeNotebook(on: a)
            let file = try await write(part, in: id, on: a, after: 60)
            try await sync(a)
            try await sync(b)
            // B, on an older version, took the notebook before the ink had come, then changed it and sent it without.
            try remove(file, from: b.package(id))
            try await rename(id, to: "Renamed", on: b, after: 60)
            try await sync(b)
            XCTAssertTrue(has(file, in: cloud.package(id)), "\(title): this version leaves it in the synced copy")
            try remove(file, from: cloud.package(id))

            let report = try await sync(a)
            XCTAssertEqual(report.pulled, [id], "\(title): A doesn't wait for ink it has")
            let manifest = try await NotebookPackage(root: a, id: id).readManifest().manifest
            XCTAssertEqual(manifest.title, "Renamed", title)
            let kept = try await told(part, in: id, on: a)
            XCTAssertEqual(kept, "\(part.strokes)", "\(title): and keeps it")
            XCTAssertTrue(has(file, in: cloud.package(id)), "\(title): and puts it back")
        }
    }

    func testBothVersionsInAConflictHaveAllTheirPartsAndInk() async throws {
        for aWritesLater in [true, false] {
            let title = aWritesLater ? "A later" : "B later", id = try await makeNotebook(on: a)
            var files: [Part: String] = [:]
            for part in Part.allCases { files[part] = try await write(part, in: id, on: a, after: 60) }
            try await sync(a)
            try await sync(b)
            try await write(.layer, strokes: 5, in: id, on: a, after: aWritesLater ? 120 : 60)
            try await write(.cell, strokes: 4, in: id, on: b, after: aWritesLater ? 60 : 120)
            try await sync(b)
            // An older version left out ink that neither of them changed. A still has it.
            try remove(XCTUnwrap(files[.handwriting]), from: cloud.package(id))

            let report = try await sync(a)
            XCTAssertEqual(report.conflictCopies.count, 1, title)
            let copy = try XCTUnwrap(report.conflictCopies.first, title)
            let fromA = ["5", "1", "3"], fromB = ["2", "4", "3"]
            try await sync(a)
            try await sync(b)
            for root in [a!, b!] {
                let newer = try await told(in: id, on: root), older = try await told(in: copy, on: root)
                XCTAssertEqual(newer, aWritesLater ? fromA : fromB, "\(title): the newer stays under its name")
                XCTAssertEqual(older, aWritesLater ? fromB : fromA, "\(title): the older is the copy")
                let kept = try await NotebookPackage(root: root, id: id).readManifest().manifest
                let copied = try await NotebookPackage(root: root, id: copy).readManifest().manifest
                XCTAssertEqual(kept.title, "Notes", title)
                XCTAssertNotEqual(copied.title, "Notes", title)
                for page in [kept.pages[0], copied.pages[0]] {
                    XCTAssertEqual(page.layers.map(\.name), ["Paper", "Notes"], title)
                    XCTAssertEqual(page.items.compactMap(\.table).first?.cells.first?.text, "Force", title)
                }
            }
        }
    }

    func testInkAnOlderVersionLeftADeviceWithoutIsTakenOnceThisOneRuns() async throws {
        let id = try await makeNotebook(on: a)
        let file = try await write(.layer, in: id, on: a, after: 60)
        try await sync(a)
        try await sync(b)
        // B's older version took the notebook before the ink had come. It had looked for pictures, and knew nothing of ink.
        try remove(file, from: b.package(id))
        var state = SyncState.read(b)
        XCTAssertTrue(state.itemsChecked)
        state.inkChecked = false
        try state.write(b)

        let report = try await sync(b)
        XCTAssertEqual(report.pulled, [id])
        let ink = try await told(.layer, in: id, on: b)
        XCTAssertEqual(ink, "2")
        XCTAssertTrue(SyncState.read(b).inkChecked)
        XCTAssertEqual(SyncState.read(b).itemless, [])

        // Lost without a note once more, it would only be found by another look.
        try remove(file, from: b.package(id))
        let quiet = try await sync(b)
        XCTAssertEqual(quiet, SyncReport(), "the notebooks are looked through once")
        XCTAssertFalse(has(file, in: b.package(id)))
    }

    func testThatInkWasLookedForOutlastsTheAppAndAnotherSyncedCopy() throws {
        XCTAssertFalse(SyncState().inkChecked)
        var state = SyncState()
        state.inkChecked = true
        state.startAgain()
        XCTAssertTrue(state.inkChecked)
        try state.write(a)
        XCTAssertTrue(SyncState.read(a).inkChecked)
    }
}
