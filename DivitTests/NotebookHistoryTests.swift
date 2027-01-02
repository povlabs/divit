import XCTest
import PencilKit
import SwiftData
@testable import Divit

/// A time the test moves on by hand.
private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date.now

    var now: Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    var isUp: Bool { lock.withLock { raised } }
    func raise() { lock.withLock { raised = true } }
}

/// Earlier versions of a notebook: when one is saved, what it holds, who may read it, and that it stays on this device.
@MainActor
final class NotebookHistoryTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private let clock = Clock()
    private let paper = PageDefaults(template: .grid, paperColor: .white, pageSize: .letter)

    private func makeStore() throws -> LibraryStore {
        let schema = LibraryIndex.schema
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        containers.append(container)
        let suite = "divit-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return LibraryStore(root: temporaryRoot(self), context: container.mainContext, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
    }

    private func makeNotebook(_ title: String = "Physics", pages: Int = 2, in store: LibraryStore) async throws -> NotebookDocument {
        let manifest = NotebookManifest(title: title, defaults: paper, pages: (0..<pages).map { _ in paper.newPage() })
        try await NotebookPackage(root: store.root, id: manifest.id).create(manifest)
        store.index(manifest)
        let document = try await NotebookDocument.open(manifest.id, root: store.root)
        document.historyClock = { [clock] in clock.now }
        return document
    }

    private func ink(_ strokes: Int) -> PKDrawing {
        PKDrawing(strokes: (0..<strokes).map { dot(at: CGPoint(x: 60 + CGFloat($0) * 20, y: 80)) })
    }

    private func save(_ document: NotebookDocument, file: StaticString = #filePath, line: UInt = #line) async {
        let saved = await document.flush()
        XCTAssertTrue(saved, file: file, line: line)
    }

    private func write(_ strokes: Int, on page: UUID, in document: NotebookDocument, file: StaticString = #filePath, line: UInt = #line) async {
        _ = await document.ink(page)
        document.canvasDidChangeInk(page, to: ink(strokes))
        await save(document, file: file, line: line)
    }

    private func strokes(_ version: NotebookVersion, page: UUID, in store: LibraryStore) async throws -> Int {
        try await store.version(version.id, of: version.notebookID).drawing(page).strokes.count
    }

    private func strokes(onDisk page: UUID, of id: UUID, in root: StorageRoot) async -> Int {
        guard case .ink(let drawing, _) = await NotebookPackage(root: root, id: id).readInk(page) else { return 0 }
        return drawing.strokes.count
    }

    private func newest(of id: UUID, in store: LibraryStore) async throws -> NotebookVersion {
        let versions = try await store.versions(of: id)
        return try XCTUnwrap(versions.first)
    }

    private func refusal<Value: Sendable>(_ work: @MainActor () async throws -> Value) async -> HistoryError? {
        do {
            _ = try await work()
            return nil
        } catch {
            return error as? HistoryError
        }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    /// Nothing can be written to history while a plain file stands in its place.
    private func blockHistory(of root: StorageRoot) throws {
        try? FileManager.default.removeItem(at: root.history)
        try Data("blocker".utf8).write(to: root.history)
    }

    // MARK: When a version is saved

    func testAVersionIsSavedAtTheFirstSaveAndThenEveryFiveMinutes() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), page = document.pages[0].id
        let start = clock.now
        for minute in 0...11 {
            await write(minute + 1, on: page, in: document)
            clock.advance(60)
        }
        let versions = try await store.versions(of: document.id)
        XCTAssertEqual(versions.map { Int(($0.savedAt.timeIntervalSince(start) / 60).rounded()) }, [10, 5, 0], "newest first")
        XCTAssertEqual(Set(versions.map(\.reason)), [.editing])
        var held: [Int] = []
        for version in versions { held.append(try await strokes(version, page: page, in: store)) }
        XCTAssertEqual(held, [10, 5, 0], "each holds the notebook as it was just before that save")
    }

    func testASaveThatChangesNothingWrittenSavesNoVersion() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), page = document.pages[0].id
        await write(1, on: page, in: document)
        let before = try await store.versions(of: document.id)
        XCTAssertEqual(before.count, 1)

        clock.advance(3600)
        document.noteOpened()
        document.noteCurrentPage(1)
        document.updateLibraryState { $0.isFavorite = true }
        await save(document)
        let after = try await store.versions(of: document.id)
        XCTAssertEqual(after, before)

        await write(2, on: page, in: document)
        let written = try await store.versions(of: document.id)
        XCTAssertEqual(written.count, 2, "writing does")
        let held = try await strokes(written[0], page: page, in: store)
        XCTAssertEqual(held, 1)
    }

    func testASyncSavesAVersionBeforeItBringsInANewerCopy() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, page = document.pages[0].id
        let cloud = CloudFolder(url: temporaryRoot(self).url), other = temporaryRoot(self)
        await write(3, on: page, in: document)
        _ = try await LibrarySync.run(root: store.root, cloud: cloud)
        _ = try await LibrarySync.run(root: other, cloud: cloud)
        try await edit(id, on: other, strokes: 7)
        _ = try await LibrarySync.run(root: other, cloud: cloud)

        let report = try await LibrarySync.run(root: store.root, cloud: cloud)
        XCTAssertEqual(report.pulled, [id])
        let now = await strokes(onDisk: page, of: id, in: store.root)
        XCTAssertEqual(now, 7)
        let versions = try await store.versions(of: id)
        XCTAssertEqual(versions.map(\.reason), [.sync, .editing])
        let contents = try await store.version(versions[0].id, of: id)
        XCTAssertEqual(contents.manifest.pages.map(\.id), document.pages.map(\.id))
        XCTAssertEqual(try contents.drawing(page).strokes.count, 3)
    }

    /// Another device writes in the notebook a minute later.
    private func edit(_ id: UUID, on root: StorageRoot, strokes: Int) async throws {
        let package = NotebookPackage(root: root, id: id)
        var manifest = try await package.readManifest().manifest
        manifest.modifiedAt = manifest.modifiedAt.addingTimeInterval(60)
        _ = try await package.write(SaveSnapshot(manifest: manifest, ink: [manifest.pages[0].id: ink(strokes)]))
    }

    func testAVersionIsSavedBeforeAPageIsDeleted() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), page = document.pages[0].id
        await write(1, on: page, in: document)
        clock.advance(60)
        await write(2, on: page, in: document)
        let before = try await store.versions(of: document.id)
        XCTAssertEqual(before.count, 1, "a minute is too soon for another")

        clock.advance(60)
        document.removePages([page])
        await save(document)
        let versions = try await store.versions(of: document.id)
        XCTAssertEqual(versions.map(\.reason), [.delete, .editing])
        XCTAssertEqual(versions[0].pageCount, 2)
        let held = try await strokes(versions[0], page: page, in: store)
        XCTAssertEqual(held, 2)
    }

    func testAVersionIsSavedBeforeAMoveToRecentlyDeleted() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), page = document.pages[0].id
        await write(1, on: page, in: document)
        clock.advance(60)
        await write(2, on: page, in: document)

        store.moveToTrash([try XCTUnwrap(store.record(document.id))])
        let versions = try await store.versions(of: document.id)
        XCTAssertEqual(versions.map(\.reason), [.delete, .editing])
        let held = try await strokes(versions[0], page: page, in: store)
        XCTAssertEqual(held, 2)
    }

    func testAVersionIsSavedBeforeASyncMovesANotebookToRecentlyDeleted() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, page = document.pages[0].id
        let cloud = CloudFolder(url: temporaryRoot(self).url), other = temporaryRoot(self)
        await write(2, on: page, in: document)
        _ = try await LibrarySync.run(root: store.root, cloud: cloud)
        _ = try await LibrarySync.run(root: other, cloud: cloud)
        _ = try await NotebookPackage(root: other, id: id).updateManifest {
            $0.library.deletedAt = .now
            $0.library.stampChange(.deleted, at: .now)
        }
        _ = try await LibrarySync.run(root: other, cloud: cloud)

        let report = try await LibrarySync.run(root: store.root, cloud: cloud)
        XCTAssertEqual(report.stateReceived, [id])
        let versions = try await store.versions(of: id)
        XCTAssertEqual(versions.map(\.reason), [.delete, .editing])
        let held = try await strokes(versions[0], page: page, in: store)
        XCTAssertEqual(held, 2)
    }

    // MARK: What a version holds

    func testAVersionStaysWholeOnceTheNotebookHasDroppedItsFiles() async throws {
        let store = try makeStore(), document = try await makeNotebook("Lecture", in: store), package = document.package
        let pages = document.pages.map(\.id)
        let pictureData = Data("picture".utf8), audioData = Data("audio".utf8)
        let picture = try await package.writeAsset(pictureData, ext: "png"), audio = try await package.writeAsset(audioData, ext: "m4a")
        let recording = RecordingEntry(id: UUID(), file: audio, createdAt: .now, duration: 4)
        document.addRecording(recording)
        document.updateItems(onPage: pages[1], actionName: "Add Picture") {
            $0.append(PageItem(content: .image(file: picture), center: CGPoint(x: 100, y: 100), size: CGSize(width: 80, height: 60)))
        }
        await write(3, on: pages[0], in: document)

        clock.advance(60)
        document.removePages([pages[0]])
        document.updateItems(onPage: pages[1], actionName: "Delete Picture") { $0.removeAll() }
        document.removeRecording(recording.id)
        document.rename("Lecture, tidied")
        await save(document)
        await document.collectGarbage()
        XCTAssertFalse(exists(package.assetURL(picture)) || exists(package.assetURL(audio)) || exists(package.inkURL(pages[0])), "the notebook let its own go")

        let version = try await newest(of: document.id, in: store)
        XCTAssertEqual(version.title, "Lecture")
        let contents = try await store.version(version.id, of: document.id)
        XCTAssertEqual(contents.manifest.title, "Lecture")
        XCTAssertEqual(contents.manifest.pages.map(\.id), pages)
        XCTAssertEqual(try contents.drawing(pages[0]).strokes.count, 3)
        XCTAssertEqual(try contents.drawing(pages[1]).strokes.count, 0, "a page that had no ink is empty")
        XCTAssertEqual(contents.manifest.pages[1].items.map(\.assetFile), [picture])
        XCTAssertEqual(contents.manifest.recordings.map(\.id), [recording.id])
        XCTAssertEqual(try Data(contentsOf: contents.assetURL(picture)), pictureData)
        XCTAssertEqual(try Data(contentsOf: contents.assetURL(audio)), audioData)
    }

    func testStrokesWrittenWhileAVersionIsSavedStayOutOfIt() async throws {
        let store = try makeStore(), document = try await makeNotebook(pages: 100, in: store), page = document.pages[0].id
        for each in document.pages {
            _ = await document.ink(each.id)
            document.canvasDidChangeInk(each.id, to: ink(1))
        }
        await save(document)
        clock.advance(360)

        let reached = Flag(), gate = DispatchSemaphore(value: 0)
        SaveInterruption.observe { point, _ in
            guard point == .beforeVersionRecord, !reached.isUp else { return }
            reached.raise()
            gate.wait()
        }
        defer { SaveInterruption.observe(nil) }
        _ = await document.ink(page)
        document.canvasDidChangeInk(page, to: ink(2))
        let saving = Task { await document.save() }
        await waitUntil { reached.isUp }
        XCTAssertTrue(reached.isUp, "a version is being saved")
        document.canvasDidChangeInk(page, to: ink(3))
        XCTAssertEqual(document.loadedInk(page)?.strokes.count, 3, "the document takes them at once")
        gate.signal()
        _ = await saving.value
        await save(document)

        let onDisk = await strokes(onDisk: page, of: document.id, in: store.root)
        XCTAssertEqual(onDisk, 3)
        let version = try await newest(of: document.id, in: store)
        XCTAssertEqual(version.pageCount, 100)
        let held = try await strokes(version, page: page, in: store)
        XCTAssertEqual(held, 1)
    }

    // MARK: Locked notebooks

    func testVersionsOfALockedNotebookAreRefusedUntilItIsUnlocked() async throws {
        let store = try makeStore(), document = try await makeNotebook("Diary", in: store), id = document.id
        await write(1, on: document.pages[0].id, in: document)
        let version = try await newest(of: id, in: store)
        addTeardownBlock { @MainActor in NotebookLock.shared.lock(id) }

        // The version is from before the lock, which covers it all the same.
        store.setLocked(true, for: [try XCTUnwrap(store.record(id))])
        var listing = await refusal { try await store.versions(of: id) }
        var reading = await refusal { try await store.version(version.id, of: id) }
        XCTAssertEqual([listing, reading], [.locked, .locked])

        NotebookLock.shared.keepOpen(id)
        listing = await refusal { try await store.versions(of: id) }
        reading = await refusal { try await store.version(version.id, of: id) }
        XCTAssertEqual([listing, reading], [nil, nil])
    }

    func testALockOnlyTheFileKnowsOfIsEnough() async throws {
        let store = try makeStore(), document = try await makeNotebook("Diary", in: store), id = document.id
        await write(1, on: document.pages[0].id, in: document)
        _ = try await document.package.updateLibraryState { $0.isLocked = true }
        XCTAssertEqual(store.record(id)?.isLocked, false)
        let listing = await refusal { try await store.versions(of: id) }
        XCTAssertEqual(listing, .locked)
    }

    func testAnUnknownNotebookOrVersionIsMissing() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store)
        let notebook = await refusal { try await store.versions(of: UUID()) }
        let version = await refusal { try await store.version(UUID(), of: document.id) }
        XCTAssertEqual([notebook, version], [.missing, .missing])
    }

    // MARK: When history can't be written

    func testAnEditIsSavedWhileHistoryCannotBeWritten() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), page = document.pages[0].id
        try blockHistory(of: store.root)
        await write(1, on: page, in: document)
        XCTAssertEqual(document.saveState, .saved)
        XCTAssertFalse(document.notices.contains { $0.kind == .saveFailed })
        let onDisk = await strokes(onDisk: page, of: document.id, in: store.root)
        XCTAssertEqual(onDisk, 1)

        try FileManager.default.removeItem(at: store.root.history)
        await write(2, on: page, in: document)
        let versions = try await store.versions(of: document.id)
        XCTAssertEqual(versions.count, 1, "the next save tries again")
        let held = try await strokes(versions[0], page: page, in: store)
        XCTAssertEqual(held, 1)
    }

    func testASyncLeavesANotebookItCannotKeepAVersionOf() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, page = document.pages[0].id
        let cloud = CloudFolder(url: temporaryRoot(self).url), other = temporaryRoot(self)
        await write(3, on: page, in: document)
        _ = try await LibrarySync.run(root: store.root, cloud: cloud)
        _ = try await LibrarySync.run(root: other, cloud: cloud)
        try await edit(id, on: other, strokes: 7)
        _ = try await LibrarySync.run(root: other, cloud: cloud)

        try blockHistory(of: store.root)
        let refused = try await LibrarySync.run(root: store.root, cloud: cloud)
        XCTAssertEqual(refused.failed.map(\.id), [id])
        XCTAssertEqual(refused.pulled, [])
        let kept = await strokes(onDisk: page, of: id, in: store.root)
        XCTAssertEqual(kept, 3)

        try FileManager.default.removeItem(at: store.root.history)
        let report = try await LibrarySync.run(root: store.root, cloud: cloud)
        XCTAssertEqual(report.pulled, [id])
        XCTAssertEqual(report.conflictCopies, [])
        let arrived = await strokes(onDisk: page, of: id, in: store.root)
        XCTAssertEqual(arrived, 7)
        let version = try await newest(of: id, in: store)
        let held = try await strokes(version, page: page, in: store)
        XCTAssertEqual(held, 3)
    }

    // MARK: What leaves the device

    /// The files of a package, without thumbnails, which don't travel.
    private func files(in package: URL) throws -> Set<String> {
        let paths = try FileManager.default.subpathsOfDirectory(atPath: package.path(percentEncoded: false))
        return Set(paths.filter { !$0.hasPrefix("thumbs") && !($0 as NSString).pathExtension.isEmpty })
    }

    func testHistoryIsNotSyncedBackedUpOrExported() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id
        let deleted = document.pages[0].id, kept = document.pages[1].id
        for count in 1...3 {
            await write(count, on: deleted, in: document)
            await write(count, on: kept, in: document)
            clock.advance(360)
        }
        document.removePages([deleted])
        await save(document)
        await document.collectGarbage()
        let versions = try await store.versions(of: id)
        XCTAssertGreaterThan(versions.count, 2)
        let own = try files(in: store.root.package(id))
        XCTAssertFalse(own.contains { $0.contains(deleted.uuidString) })

        let cloud = CloudFolder(url: temporaryRoot(self).url)
        _ = try await LibrarySync.run(root: store.root, cloud: cloud)
        XCTAssertEqual(try files(in: cloud.package(id)), own)
        XCTAssertFalse(exists(cloud.url.appending(path: "History")))

        let backup = try await store.makeBackup()
        addTeardownBlock { try? FileManager.default.removeItem(at: backup) }
        let restored = try makeStore()
        _ = try await restored.restoreBackup(from: backup)
        XCTAssertEqual(try files(in: restored.root.package(id)), own)
        XCTAssertFalse(exists(restored.root.history))

        let export = try await store.makeNotebookFile(of: [id])
        addTeardownBlock { try? FileManager.default.removeItem(at: export.deletingLastPathComponent()) }
        let imported = try makeStore()
        _ = try await imported.importNotebooks(from: export, shelf: nil)
        XCTAssertEqual(try files(in: imported.root.package(id)), own)
        XCTAssertFalse(exists(imported.root.history))
    }

    func testADuplicateStartsWithoutHistory() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store)
        await write(1, on: document.pages[0].id, in: document)
        let copy = try await store.duplicate(try XCTUnwrap(store.record(document.id)))
        let versions = try await store.versions(of: copy)
        XCTAssertEqual(versions, [])
    }
}
