import XCTest
import PencilKit
import SwiftData
@testable import Divit

/// Pages taken out of a notebook: kept on this device, listed, and put back where they were.
@MainActor
final class DeletedPageTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private let start = Date.now
    private let paper = PageDefaults(template: .grid, paperColor: .white, pageSize: .letter)
    private var registry: DocumentRegistry { .shared }

    private func makeStore(_ root: StorageRoot? = nil) throws -> LibraryStore {
        let schema = LibraryIndex.schema
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        containers.append(container)
        let suite = "divit-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return LibraryStore(root: root ?? temporaryRoot(self), context: container.mainContext, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
    }

    /// Opens a notebook as an editor does, and lets go of it when the test ends.
    private func open(_ id: UUID, in store: LibraryStore) async throws -> NotebookDocument {
        let document = try await registry.open(id, root: store.root, scene: nil) { _ in }
        addTeardownBlock { @MainActor in DocumentRegistry.shared.unregister(id, document: document) }
        return document
    }

    private func makeNotebook(pages: Int = 3, in store: LibraryStore) async throws -> NotebookDocument {
        let manifest = NotebookManifest(title: "Physics", defaults: paper, pages: (0..<pages).map { _ in paper.newPage() })
        try await NotebookPackage(root: store.root, id: manifest.id).create(manifest)
        store.index(manifest)
        return try await open(manifest.id, in: store)
    }

    /// Saves and closes a notebook as its editor does, its old files cleared out.
    private func close(_ document: NotebookDocument, file: StaticString = #filePath, line: UInt = #line) async {
        await save(document, file: file, line: line)
        await document.collectGarbage()
        registry.unregister(document.id, document: document)
    }

    private func save(_ document: NotebookDocument, file: StaticString = #filePath, line: UInt = #line) async {
        let saved = await document.flush()
        XCTAssertTrue(saved, file: file, line: line)
    }

    private func ink(_ strokes: Int) -> PKDrawing {
        PKDrawing(strokes: (0..<strokes).map { dot(at: CGPoint(x: 60 + CGFloat($0) * 20, y: 80)) })
    }

    private func write(_ strokes: Int, on page: UUID, in document: NotebookDocument) async {
        _ = await document.ink(page)
        document.canvasDidChangeInk(page, to: ink(strokes))
    }

    private func step(_ document: NotebookDocument, _ change: () -> Void) {
        document.undoManager.beginUndoGrouping()
        change()
        document.undoManager.endUndoGrouping()
    }

    private func picture(_ file: String) -> PageItem {
        PageItem(content: .image(file: file), center: CGPoint(x: 100, y: 100), size: CGSize(width: 80, height: 60))
    }

    private func strokes(onDisk page: UUID, of id: UUID, in root: StorageRoot) async -> Int {
        guard case .ink(let drawing, _) = await NotebookPackage(root: root, id: id).readInk(page) else { return 0 }
        return drawing.strokes.count
    }

    private func listed(_ id: UUID, in store: LibraryStore) async throws -> [UUID] {
        try await store.deletedPages(of: id).map(\.id)
    }

    private func manifest(of id: UUID, in root: StorageRoot) async throws -> NotebookManifest {
        try await NotebookPackage(root: root, id: id).readManifest().manifest
    }

    private func refusal(_ work: @MainActor () async throws -> Void) async -> HistoryError? {
        do {
            try await work()
            return nil
        } catch {
            return error as? HistoryError
        }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    // MARK: Putting back

    func testAPageComesBackWholeAfterTheNotebookWasClosed() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, package = document.package
        let pages = document.pages.map(\.id), page = pages[1]
        let files = ["picture": "png", "note": "m4a", "lecture": "m4a"]
        var names: [String: String] = [:]
        for (content, ext) in files { names[content] = try await package.writeAsset(Data(content.utf8), ext: ext) }
        let pictureFile = try XCTUnwrap(names["picture"]), noteFile = try XCTUnwrap(names["note"]), lectureFile = try XCTUnwrap(names["lecture"])
        let note = PageItem(content: .voice(VoiceNote(file: noteFile, duration: 3)), center: CGPoint(x: 200, y: 200), size: CGSize(width: 120, height: 40))
        document.updateItems(onPage: page, actionName: "Add") { $0 += [self.picture(pictureFile), note] }
        var lecture = RecordingEntry(id: UUID(), file: lectureFile, createdAt: .now, duration: 4)
        lecture.inkedPages = [page]
        document.addRecording(lecture)
        await write(2, on: page, in: document)
        await save(document)

        document.canvasDidChangeInk(page, to: ink(3))
        document.removePages([page])
        document.removeRecording(lecture.id)
        await close(document)
        for name in names.values { XCTAssertFalse(exists(package.assetURL(name)), "the notebook let its own go") }
        XCTAssertFalse(exists(package.inkURL(page)))

        let reopened = try await open(id, in: store)
        XCTAssertEqual(reopened.pages.map(\.id), [pages[0], pages[2]])
        let deleted = try await listed(id, in: store)
        XCTAssertEqual(deleted, [page])
        let place = try await store.putBackPage(page, in: id)
        XCTAssertEqual(place, 1)
        XCTAssertEqual(reopened.pages.map(\.id), pages)
        let drawn = await reopened.ink(page).strokes.count
        XCTAssertEqual(drawn, 3, "with the stroke no save had written yet")
        XCTAssertEqual(reopened.pages[1].items.flatMap(\.files), [pictureFile, noteFile])
        XCTAssertEqual(reopened.manifest.recordings.map(\.id), [lecture.id])
        let left = try await listed(id, in: store)
        XCTAssertEqual(left, [])

        // It stays whole once the notebook is closed again.
        await close(reopened)
        for (content, name) in names { XCTAssertEqual(try Data(contentsOf: package.assetURL(name)), Data(content.utf8)) }
        let kept = await strokes(onDisk: page, of: id, in: store.root)
        XCTAssertEqual(kept, 3)
    }

    func testAPageComesBackInANotebookThatIsNotOpen() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, pages = document.pages.map(\.id)
        await write(2, on: pages[0], in: document)
        document.removePages([pages[0]])
        await close(document)
        let before = try await manifest(of: id, in: store.root)

        let place = try await store.putBackPage(pages[0], in: id, now: start.addingTimeInterval(-3600))
        XCTAssertEqual(place, 0)
        let after = try await manifest(of: id, in: store.root)
        XCTAssertEqual(after.pages.map(\.id), pages)
        XCTAssertGreaterThan(after.modifiedAt, before.modifiedAt, "so a sync sends it on, even by a clock that was put back")
        let held = await strokes(onDisk: pages[0], of: id, in: store.root)
        XCTAssertEqual(held, 2)
        XCTAssertEqual(store.record(id)?.pageCount, 3)
        let again = await refusal { try await store.putBackPage(pages[0], in: id) }
        XCTAssertEqual(again, .missing, "it is no longer deleted")
    }

    func testPuttingBackIsOneUndoStep() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, pages = document.pages.map(\.id)
        let audio = try await document.package.writeAsset(Data("audio".utf8), ext: "m4a")
        var recording = RecordingEntry(id: UUID(), file: audio, createdAt: .now, duration: 4)
        recording.inkedPages = [pages[1]]
        document.addRecording(recording)
        await write(2, on: pages[1], in: document)
        document.removePages([pages[1]])
        document.removeRecording(recording.id)
        await close(document)

        let reopened = try await open(id, in: store)
        try await store.putBackPage(pages[1], in: id)
        XCTAssertEqual(reopened.pages.map(\.id), pages)
        reopened.undoManager.undo()
        XCTAssertEqual(reopened.pages.map(\.id), [pages[0], pages[2]])
        XCTAssertEqual(reopened.manifest.recordings, [])
        let listedAgain = try await listed(id, in: store)
        XCTAssertEqual(listedAgain, [pages[1]])
        reopened.undoManager.redo()
        XCTAssertEqual(reopened.pages.map(\.id), pages)
        XCTAssertEqual(reopened.manifest.recordings.map(\.id), [recording.id])
        let drawn = await reopened.ink(pages[1]).strokes.count
        XCTAssertEqual(drawn, 2)
    }

    func testNeighboursComeBackInTheOrderTheyHad() async throws {
        let store = try makeStore(), document = try await makeNotebook(pages: 5, in: store), id = document.id
        let pages = document.pages.map(\.id)
        let orders = [[1, 2, 3], [1, 3, 2], [2, 1, 3], [2, 3, 1], [3, 1, 2], [3, 2, 1]]
        // Deleted together, one at a time with a save after each, and one at a time within one save.
        for deletions in [[[1, 2, 3]], [[2], [1], [3]], [[3], [1, 2]]] {
            for savesEach in [true, false] {
                for order in orders {
                    for deletion in deletions {
                        document.removePages(deletion.map { pages[$0] })
                        if savesEach { await save(document) }
                    }
                    for page in order { try await store.putBackPage(pages[page], in: id) }
                    XCTAssertEqual(document.pages.map(\.id), pages, "deleted \(deletions), put back \(order)")
                }
            }
        }
    }

    func testAPageGoesAfterTheNearestOneStillThere() {
        let pages = (0..<4).map { _ in paper.newPage() }, ids = pages.map(\.id), added = UUID()
        let deleted = DeletedPage(page: pages[2], deletedAt: start, order: ids, recordings: [])
        XCTAssertEqual(deleted.place(in: [ids[0], ids[1], ids[3]]), 2)
        XCTAssertEqual(deleted.place(in: [ids[0], added, ids[3]]), 1)
        XCTAssertEqual(deleted.place(in: [ids[3], ids[1], added]), 2, "the others have moved")
        XCTAssertEqual(deleted.place(in: [added, ids[3]]), 0)
    }

    // MARK: Undo and redo

    func testUndoTakesAPageOffTheListAndRedoPutsItBackOn() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, pages = document.pages.map(\.id)
        document.undoManager.groupsByEvent = false
        _ = await document.ink(pages[1])
        step(document) { document.canvasDidChangeInk(pages[1], to: ink(2)) }
        step(document) { document.removePages([pages[1]]) }
        await save(document)
        var deleted = try await listed(id, in: store)
        XCTAssertEqual(deleted, [pages[1]])

        document.undoManager.undo()
        await save(document)
        XCTAssertEqual(document.pages.map(\.id), pages)
        let drawn = await strokes(onDisk: pages[1], of: id, in: store.root)
        XCTAssertEqual(drawn, 2)
        deleted = try await listed(id, in: store)
        XCTAssertEqual(deleted, [])

        document.undoManager.redo()
        await save(document)
        XCTAssertEqual(document.pages.map(\.id), [pages[0], pages[2]])
        deleted = try await listed(id, in: store)
        XCTAssertEqual(deleted, [pages[1]])
    }

    func testAPageDeletedAndBroughtBackBeforeASaveIsNeverListed() async throws {
        let store = try makeStore(), document = try await makeNotebook(pages: 1, in: store), page = document.pages[0].id
        document.undoManager.groupsByEvent = false
        step(document) { document.removePages([page]) }
        document.undoManager.undo()
        await save(document)
        XCTAssertEqual(document.pages.map(\.id), [page])
        let deleted = try await listed(document.id, in: store)
        XCTAssertEqual(deleted, [], "nor is the blank page that stood in for it")
    }

    // MARK: The list

    func testTheLastDeletedIsFirstAndIsGoneAfterThirtyDays() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, pages = document.pages.map(\.id)
        let start = start, day: TimeInterval = 24 * 3600
        document.historyClock = { start }
        document.removePages([pages[2]])
        await save(document)
        document.historyClock = { start.addingTimeInterval(2 * day) }
        document.removePages([pages[0]])
        await save(document)
        let both = try await store.deletedPages(of: id, now: start.addingTimeInterval(29 * day))
        XCTAssertEqual(both.map(\.id), [pages[0], pages[2]])
        XCTAssertEqual(both.map(\.deletedAt), [start.addingTimeInterval(2 * day), start])
        let later = try await store.deletedPages(of: id, now: start.addingTimeInterval(31 * day))
        XCTAssertEqual(later.map(\.id), [pages[0]])
        let refused = await refusal { try await store.putBackPage(pages[2], in: id, now: start.addingTimeInterval(31 * day)) }
        XCTAssertEqual(refused, .missing)
    }

    // MARK: Sync

    func testADeletedPageOutlivesASyncThatReplacesTheNotebook() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, pages = document.pages.map(\.id)
        let cloud = CloudFolder(url: temporaryRoot(self).url), other = temporaryRoot(self)
        let file = try await document.package.writeAsset(Data("picture".utf8), ext: "png")
        document.updateItems(onPage: pages[1], actionName: "Add Picture") { $0.append(self.picture(file)) }
        await write(3, on: pages[1], in: document)
        document.removePages([pages[1]])
        await close(document)
        _ = try await LibrarySync.run(root: store.root, cloud: cloud)
        _ = try await LibrarySync.run(root: other, cloud: cloud)

        let there = NotebookPackage(root: other, id: id)
        var changed = try await there.readManifest().manifest
        changed.modifiedAt = changed.modifiedAt.addingTimeInterval(60)
        _ = try await there.write(SaveSnapshot(manifest: changed, ink: [pages[0]: ink(7)]))
        _ = try await LibrarySync.run(root: other, cloud: cloud)
        let report = try await LibrarySync.run(root: store.root, cloud: cloud)
        XCTAssertEqual(report.pulled, [id])

        let deleted = try await listed(id, in: store)
        XCTAssertEqual(deleted, [pages[1]])
        try await store.putBackPage(pages[1], in: id)
        let after = try await manifest(of: id, in: store.root)
        XCTAssertEqual(after.pages.map(\.id), pages)
        XCTAssertEqual(after.pages[1].items.map(\.assetFile), [file])
        XCTAssertEqual(try Data(contentsOf: NotebookPackage(root: store.root, id: id).assetURL(file)), Data("picture".utf8))
        let back = await strokes(onDisk: pages[1], of: id, in: store.root), synced = await strokes(onDisk: pages[0], of: id, in: store.root)
        XCTAssertEqual([back, synced], [3, 7])
    }

    // MARK: Locked notebooks

    func testALockedNotebookGivesNothingBackUntilItIsUnlocked() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, pages = document.pages.map(\.id)
        await write(2, on: pages[1], in: document)
        await save(document)
        document.removePages([pages[1]])
        await close(document)
        let versions = try await store.versions(of: id), version = try XCTUnwrap(versions.first)
        store.setLocked(true, for: [try XCTUnwrap(store.record(id))])
        await store.finishWriting(id)
        addTeardownBlock { @MainActor in NotebookLock.shared.lock(id) }
        let file = document.package.manifestURL, before = try Data(contentsOf: file)

        let refused = [await refusal { _ = try await store.deletedPages(of: id) },
                       await refusal { try await store.putBackPage(pages[1], in: id) },
                       await refusal { try await store.restoreVersion(version.id, of: id) },
                       await refusal { try await store.makeNotebook(fromVersion: version.id, of: id) }]
        XCTAssertEqual(refused, [.locked, .locked, .locked, .locked])
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(store.root.packageIDs(), [id])

        NotebookLock.shared.keepOpen(id)
        let after = try await store.versions(of: id), deleted = try await listed(id, in: store)
        XCTAssertEqual(after, versions)
        XCTAssertEqual(deleted, [pages[1]])
        try await store.putBackPage(pages[1], in: id)
        let back = try await manifest(of: id, in: store.root)
        XCTAssertEqual(back.pages.map(\.id), pages)
    }

    // MARK: When something goes wrong

    func testFilesOfAPageThatCouldNotBeKeptStayInTheNotebook() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, package = document.package
        let pages = document.pages.map(\.id)
        let file = try await package.writeAsset(Data("picture".utf8), ext: "png")
        document.updateItems(onPage: pages[1], actionName: "Add Picture") { $0.append(self.picture(file)) }
        await write(2, on: pages[1], in: document)
        await save(document)

        // Nothing can be written to history while a plain file stands in its place.
        try FileManager.default.removeItem(at: store.root.history)
        try Data("blocker".utf8).write(to: store.root.history)
        document.canvasDidChangeInk(pages[1], to: ink(3))
        document.removePages([pages[1]])
        await close(document)
        XCTAssertFalse(document.notices.contains { $0.kind == .saveFailed })
        let saved = try await manifest(of: id, in: store.root)
        XCTAssertEqual(saved.pages.map(\.id), [pages[0], pages[2]])

        // Another sitting doesn't clear them away either.
        let second = try await open(id, in: store)
        await close(second)
        XCTAssertTrue(exists(package.assetURL(file)))
        let held = await strokes(onDisk: pages[1], of: id, in: store.root)
        XCTAssertEqual(held, 3)

        try FileManager.default.removeItem(at: store.root.history)
        let third = try await open(id, in: store)
        await close(third)
        XCTAssertFalse(exists(package.assetURL(file)) || exists(package.inkURL(pages[1])) || exists(package.removedPagesURL), "history has them now")
        try await store.putBackPage(pages[1], in: id)
        let back = try await manifest(of: id, in: store.root), drawn = await strokes(onDisk: pages[1], of: id, in: store.root)
        XCTAssertEqual(back.pages.map(\.id), pages)
        XCTAssertEqual(drawn, 3)
        XCTAssertTrue(exists(package.assetURL(file)))
    }

    func testAnAppEndedWhileAPageIsDeletedStillHasThePage() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, pages = document.pages.map(\.id)
        await write(1, on: pages[1], in: document)
        await save(document)
        document.canvasDidChangeInk(pages[1], to: ink(2))
        document.removePages([pages[1]])

        // The page is in history by then, and the manifest still names it.
        let source = store.root.url, ended = StorageRoot(url: temporaryRoot(self).url.appending(path: "after-quit", directoryHint: .isDirectory))
        SaveInterruption.observe { point, _ in
            if point == .beforeManifest { try? FileManager.default.copyItem(at: source, to: ended.url) }
        }
        defer { SaveInterruption.observe(nil) }
        await save(document)
        SaveInterruption.observe(nil)
        registry.unregister(id, document: document)

        let next = try makeStore(ended), opened = try await open(id, in: next)
        XCTAssertEqual(opened.pages.map(\.id), pages)
        XCTAssertTrue(opened.notices.isEmpty)
        let drawn = await opened.ink(pages[1]).strokes.count
        XCTAssertEqual(drawn, 2)
        let deleted = try await listed(id, in: next)
        XCTAssertEqual(deleted, [], "a page that is still there isn't offered")
    }
}
