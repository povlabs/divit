import XCTest
import PencilKit
import SwiftData
@testable import Divit

/// How long earlier versions and deleted pages are kept, how much room they may take, and that what stays is whole.
@MainActor
final class HistoryCleanupTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private let start = Date.now
    private let day: TimeInterval = 24 * 3600
    private let paper = PageDefaults(template: .grid, paperColor: .white, pageSize: .letter)

    private func makeStore() throws -> LibraryStore {
        let schema = LibraryIndex.schema
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        containers.append(container)
        let suite = "divit-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return LibraryStore(root: temporaryRoot(self), context: container.mainContext, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
    }

    private func makeNotebook(pages: Int = 2, in store: LibraryStore) async throws -> NotebookDocument {
        let manifest = NotebookManifest(title: "Physics", defaults: paper, pages: (0..<pages).map { _ in paper.newPage() })
        try await NotebookPackage(root: store.root, id: manifest.id).create(manifest)
        store.index(manifest)
        return try await NotebookDocument.open(manifest.id, root: store.root)
    }

    private func save(_ document: NotebookDocument, at now: Date, file: StaticString = #filePath, line: UInt = #line) async {
        document.historyClock = { now }
        let saved = await document.flush()
        XCTAssertTrue(saved, file: file, line: line)
    }

    private func write(_ strokes: Int, on page: UUID, in document: NotebookDocument) async {
        _ = await document.ink(page)
        document.canvasDidChangeInk(page, to: PKDrawing(strokes: (0..<strokes).map { dot(at: CGPoint(x: 60 + CGFloat($0) * 20, y: 80)) }))
    }

    private func addPicture(_ file: String, to page: UUID, in document: NotebookDocument) {
        document.updateItems(onPage: page, actionName: "Add Picture") {
            $0.append(PageItem(content: .image(file: file), center: CGPoint(x: 100, y: 100), size: CGSize(width: 80, height: 60)))
        }
    }

    private func historyOf(_ id: UUID, in store: LibraryStore) -> NotebookHistory { NotebookHistory(root: store.root, id: id) }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    /// Reads every page's ink and every picture of every version, and returns the versions, newest first.
    @discardableResult
    private func readWhole(_ id: UUID, in store: LibraryStore, file: StaticString = #filePath, line: UInt = #line) async throws -> [NotebookVersion] {
        let versions = try await store.versions(of: id)
        for version in versions {
            let contents = try await store.version(version.id, of: id)
            for page in contents.manifest.pages {
                let strokes = try contents.drawing(page.id).strokes.count
                XCTAssertEqual(strokes > 0, page.inkHash != nil, file: file, line: line)
                for name in page.items.flatMap(\.files) { XCTAssertTrue(exists(contents.assetURL(name)), "\(name) is gone", file: file, line: line) }
            }
        }
        return versions
    }

    // MARK: Thinning

    func testVersionsThinOutAsTheyAge() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id
        // Three a day until yesterday, then every twenty minutes, then every five.
        var ages: [TimeInterval] = []
        for days in stride(from: 40.0, to: 1.5, by: -1) { ages += [0, 400, 7200].map { days * day - $0 } }
        ages += stride(from: 26.0 * 3600, to: 3600, by: -1200)
        ages += stride(from: 3300.0, through: 0, by: -300)
        // Each holds what the save before it wrote.
        var saved: [(at: Date, isForRestore: Bool)] = []
        for (count, age) in ages.enumerated() {
            let now = start.addingTimeInterval(-age)
            document.rename("Physics \(count)")
            await save(document, at: now)
            saved.append((now, false))
            // One of these is past the thirty days by now, and the other isn't the last of its day.
            if [35 * day, 10 * day].contains(age) {
                let restored = now.addingTimeInterval(60)
                try historyOf(id, in: store).saveVersion(for: .restore, at: restored)
                saved.append((restored, true))
                // That version holds the notebook as it is, so the next one needs something newer.
                document.rename("Physics \(count), restored")
                await save(document, at: restored)
            }
        }

        let calendar = Calendar.current
        func isLast(_ date: Date, _ unit: Calendar.Component) -> Bool {
            !saved.contains { $0.at > date && calendar.isDate($0.at, equalTo: date, toGranularity: unit) }
        }
        let expected = saved.filter { version in
            let age = start.timeIntervalSince(version.at)
            if age < 3600 { return true }
            if age < day { return isLast(version.at, .hour) }
            return age < 30 * day && (version.isForRestore || isLast(version.at, .day))
        }
        let versions = try await readWhole(id, in: store)
        XCTAssertEqual(versions.map(\.savedAt), expected.reversed().map { $0.at })
        XCTAssertEqual(versions.filter { $0.reason == .restore }.map(\.savedAt), [start.addingTimeInterval(60 - 10 * day)])
        XCTAssertLessThan(versions.count, 70)
    }

    func testANotebookLeftAloneKeepsItsNewestVersion() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), page = document.pages[0].id
        for count in 1...3 {
            await write(count, on: page, in: document)
            await save(document, at: start.addingTimeInterval(Double(count) * 360))
        }
        let before = try await store.versions(of: document.id)
        try HistoryCleanup.run(root: store.root, now: start.addingTimeInterval(90 * day))
        let after = try await readWhole(document.id, in: store)
        XCTAssertEqual(after, Array(before.prefix(1)))
    }

    // MARK: The limit

    func testTheOldestVersionsGoFirstAcrossNotebooks() async throws {
        let store = try makeStore()
        var documents: [NotebookDocument] = []
        for _ in 0..<2 {
            let document = try await makeNotebook(in: store), pages = document.pages.map(\.id)
            // Shared by every version but the first.
            addPicture(try await document.package.writeAsset(Data(count: 5000), ext: "png"), to: pages[1], in: document)
            await write(5, on: pages[1], in: document)
            documents.append(document)
        }
        for count in 1...5 {
            for (index, document) in documents.enumerated() {
                await write(count, on: document.pages[0].id, in: document)
                await save(document, at: start.addingTimeInterval(Double(count) * 360 + Double(index) * 120))
            }
        }
        for (index, document) in documents.enumerated() {
            document.removePages([document.pages[1].id])
            await save(document, at: start.addingTimeInterval(2400 + Double(index) * 120))
            await document.collectGarbage()
        }
        let now = start.addingTimeInterval(2700)
        func versions() async throws -> [NotebookVersion] {
            var all: [NotebookVersion] = []
            for document in documents { all += try await readWhole(document.id, in: store) }
            return all.sorted { $0.savedAt < $1.savedAt }
        }
        var left = try await versions()
        XCTAssertEqual(left.count, 12)
        let newest = Set(left.suffix(2).map(\.id))
        XCTAssertEqual(Set(left.suffix(2).map(\.notebookID)).count, 2)

        // A byte too many takes one version, the oldest of all.
        for _ in 0..<4 {
            let limit = HistoryCleanup.bytesUsed(root: store.root) - 1
            try HistoryCleanup.run(root: store.root, now: now, byteLimit: limit)
            XCTAssertLessThanOrEqual(HistoryCleanup.bytesUsed(root: store.root), limit)
            left.removeFirst()
            let after = try await versions()
            XCTAssertEqual(after, left)
        }
        try HistoryCleanup.run(root: store.root, now: now, byteLimit: 0)
        let last = try await versions()
        XCTAssertEqual(Set(last.map(\.id)), newest, "each notebook's newest stays, limit or not")
        for document in documents {
            let deleted = try await store.deletedPages(of: document.id, now: now)
            XCTAssertEqual(deleted.count, 1, "and so do deleted pages")
        }
    }

    func testFilesTheNotebookStillHasDoNotCount() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), page = document.pages[0].id
        let size = 300_000
        addPicture(try await document.package.writeAsset(Data(count: size), ext: "png"), to: page, in: document)
        await save(document, at: start)
        await write(1, on: page, in: document)
        await save(document, at: start.addingTimeInterval(360))
        await write(2, on: page, in: document)
        await save(document, at: start.addingTimeInterval(720))
        let before = try await store.versions(of: document.id)
        XCTAssertEqual(before.count, 3)
        XCTAssertLessThan(HistoryCleanup.bytesUsed(root: store.root), size)
        try HistoryCleanup.run(root: store.root, now: start.addingTimeInterval(720), byteLimit: size)
        let after = try await store.versions(of: document.id)
        XCTAssertEqual(after, before)

        document.updateItems(onPage: page, actionName: "Delete Picture") { $0.removeAll() }
        await save(document, at: start.addingTimeInterval(780))
        await document.collectGarbage()
        XCTAssertGreaterThan(HistoryCleanup.bytesUsed(root: store.root), size, "it does once the notebook lets it go")
    }

    // MARK: Deleted pages

    func testADeletedPageStaysThirtyDaysEvenOverTheLimit() async throws {
        let store = try makeStore(), document = try await makeNotebook(pages: 3, in: store), id = document.id, package = document.package
        let pages = document.pages.map(\.id), data = Data("picture".utf8)
        let shared = try await package.writeAsset(data, ext: "png"), own = try await package.writeAsset(data, ext: "png")
        addPicture(shared, to: pages[0], in: document)
        addPicture(own, to: pages[0], in: document)
        addPicture(shared, to: pages[1], in: document)
        await write(4, on: pages[0], in: document)
        await write(3, on: pages[1], in: document)
        await save(document, at: start.addingTimeInterval(-32 * day))
        let written = try await package.readManifest().manifest
        let expiredInk = try XCTUnwrap(written.pages[0].inkHash), keptInk = try XCTUnwrap(written.pages[1].inkHash)
        // A page is dated as it is taken out, not as that is saved.
        for (page, age) in [(pages[0], 31.0), (pages[1], 29.0)] {
            let deletedAt = start.addingTimeInterval(-age * day)
            document.historyClock = { deletedAt }
            document.removePages([page])
            await save(document, at: deletedAt)
        }
        await document.collectGarbage()

        let history = historyOf(id, in: store)
        try HistoryCleanup.run(root: store.root, now: start, byteLimit: 0)
        XCTAssertFalse(exists(history.inkURL(expiredInk)) || exists(history.assetURL(own)), "its files are gone")
        XCTAssertTrue(exists(history.inkURL(keptInk)) && exists(history.assetURL(shared)), "but not one another page needs")
        XCTAssertEqual(try history.pageRecords().map(\.deleted.id), [pages[1]])
        let listed = try await store.deletedPages(of: id, now: start)
        XCTAssertEqual(listed.map(\.id), [pages[1]])

        let place = try await store.putBackPage(pages[1], in: id, now: start)
        XCTAssertEqual(place, 0)
        let manifest = try await package.readManifest().manifest
        XCTAssertEqual(manifest.pages.map(\.id), [pages[1], pages[2]])
        XCTAssertEqual(manifest.pages[0].items.flatMap(\.files), [shared])
        XCTAssertEqual(try Data(contentsOf: package.assetURL(shared)), data)
        guard case .ink(let drawing, _) = await package.readInk(pages[1]) else { return XCTFail("its ink is missing") }
        XCTAssertEqual(drawing.strokes.count, 3)
    }

    // MARK: Files nothing needs, and ones that may be needed

    func testWhatASaveCutShortLeftIsRemoved() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), history = historyOf(document.id, in: store)
        await write(1, on: document.pages[0].id, in: document)
        await save(document, at: start)
        let before = try history.files()
        for stray in ["ink/0123.pkdrawing", "assets/\(UUID().uuidString).pdf", "manifests/0123.json", "\(UUID().uuidString).part"] {
            try Data("stray".utf8).write(to: history.directory.appending(path: stray))
        }
        try HistoryCleanup.run(root: store.root, now: start)
        XCTAssertEqual(try history.files(), before)
        try await readWhole(document.id, in: store)
    }

    func testNothingIsRemovedWhileARecordCannotBeRead() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), history = historyOf(document.id, in: store)
        for count in 1...3 {
            await write(count, on: document.pages[0].id, in: document)
            await save(document, at: start.addingTimeInterval(Double(count) * 360))
        }
        for folder in ["", "deleted/"] {
            let damaged = history.directory.appending(path: "\(folder)\(UUID().uuidString).json")
            try Data("{".utf8).write(to: damaged)
            let before = try history.files()
            try HistoryCleanup.run(root: store.root, now: start.addingTimeInterval(60 * day), byteLimit: 0)
            XCTAssertEqual(try history.files(), before)
            try FileManager.default.removeItem(at: damaged)
        }
        try HistoryCleanup.run(root: store.root, now: start.addingTimeInterval(60 * day), byteLimit: 0)
        XCTAssertEqual(try history.versions().count, 1, "and it goes on once every record can be")
    }

    // MARK: Notebooks deleted for good

    /// A notebook with a version and a deleted page.
    private func makeNotebookWithHistory(in store: LibraryStore) async throws -> UUID {
        let document = try await makeNotebook(pages: 3, in: store)
        await write(2, on: document.pages[0].id, in: document)
        await save(document, at: start)
        document.removePages([document.pages[0].id])
        await save(document, at: start)
        let history = historyOf(document.id, in: store)
        XCTAssertEqual(try history.versions().count, 2)
        XCTAssertEqual(try history.pageRecords().count, 1)
        return document.id
    }

    /// What the next launch does with what is left.
    private func sweep(_ root: StorageRoot) throws {
        LibraryStore.sweepDeleted(root: root)
        try HistoryCleanup.run(root: root)
    }

    func testANotebookDeletedForGoodTakesItsHistoryAlong() async throws {
        let store = try makeStore()
        let gone = try await makeNotebookWithHistory(in: store), kept = try await makeNotebookWithHistory(in: store)
        let record = try XCTUnwrap(store.record(gone))
        store.moveToTrash([record])
        await store.finishWriting(gone)
        XCTAssertTrue(exists(historyOf(gone, in: store).directory), "Recently Deleted keeps it")
        store.deletePermanently([record])
        XCTAssertFalse(exists(historyOf(gone, in: store).directory))
        // The files go in the background, which the sweep would race.
        let deleting = store.root.deleting.path(percentEncoded: false)
        await waitUntil { (try? FileManager.default.contentsOfDirectory(atPath: deleting)) == [] }
        try sweep(store.root)
        XCTAssertFalse(exists(store.root.deleting))
        XCTAssertEqual(try NotebookHistory.all(in: store.root).map(\.id), [kept])
        try await readWhole(kept, in: store)
    }

    func testANotebookDeletedOnAnotherDeviceTakesItsHistoryAlong() async throws {
        let store = try makeStore(), id = try await makeNotebookWithHistory(in: store)
        let cloud = CloudFolder(url: temporaryRoot(self).url), other = temporaryRoot(self)
        _ = try await LibrarySync.run(root: store.root, cloud: cloud)
        _ = try await LibrarySync.run(root: other, cloud: cloud)
        _ = try await NotebookPackage(root: other, id: id).updateManifest {
            $0.library.deletedAt = .now
            $0.library.stampChange(.deleted, at: .now)
        }
        _ = try await LibrarySync.run(root: other, cloud: cloud)
        _ = try await LibrarySync.run(root: store.root, cloud: cloud)
        XCTAssertTrue(exists(historyOf(id, in: store).directory), "Recently Deleted keeps it")

        try other.removePackage(id)
        _ = try await LibrarySync.run(root: other, cloud: cloud)
        let report = try await LibrarySync.run(root: store.root, cloud: cloud)
        XCTAssertEqual(report.removedHere, [id])
        try sweep(store.root)
        XCTAssertEqual(try NotebookHistory.all(in: store.root).map(\.id), [])
        XCTAssertFalse(exists(store.root.deleting))
    }

    func testHistoryLeftWithoutItsNotebookIsSwept() async throws {
        let store = try makeStore(), id = try await makeNotebookWithHistory(in: store)
        // The app was ended between the two moves.
        try FileManager.default.removeItem(at: store.root.package(id))
        try sweep(store.root)
        XCTAssertFalse(exists(historyOf(id, in: store).directory))
    }

    func testALibraryThatCannotBeListedIsNotTakenForAnEmptyOne() async throws {
        let store = try makeStore(), id = try await makeNotebookWithHistory(in: store), history = historyOf(id, in: store)
        let before = try history.files()
        let library = store.root.library.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: library)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: library) }
        XCTAssertThrowsError(try HistoryCleanup.run(root: store.root))
        XCTAssertEqual(try history.files(), before)
    }
}
