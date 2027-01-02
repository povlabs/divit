import XCTest
import PencilKit
import SwiftData
@testable import Divit

/// The storage as it is at one point of a save or a restore, copied there once, as if the app had ended.
private final class Ending: @unchecked Sendable {
    private let lock = NSLock()
    private var copied = false
    let root: StorageRoot

    init(in folder: URL) { root = StorageRoot(url: folder.appending(path: "after-quit", directoryHint: .isDirectory)) }

    var isCopied: Bool { lock.withLock { copied } }

    func watch(for wanted: SaveInterruption.Point, in source: StorageRoot) {
        SaveInterruption.observe { [self] point, _ in
            guard point == wanted else { return }
            lock.withLock {
                guard !copied else { return }
                copied = (try? FileManager.default.copyItem(at: source.url, to: root.url)) != nil
            }
        }
    }
}

/// Putting an earlier version back in a notebook's place, and keeping one as a notebook of its own.
@MainActor
final class HistoryRestoreTests: XCTestCase {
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

    private func makeNotebook(_ title: String = "Physics", pages: Int = 2, in store: LibraryStore) async throws -> NotebookDocument {
        let manifest = NotebookManifest(title: title, defaults: paper, pages: (0..<pages).map { _ in paper.newPage() })
        try await NotebookPackage(root: store.root, id: manifest.id).create(manifest)
        store.index(manifest)
        return try await open(manifest.id, in: store)
    }

    private func close(_ document: NotebookDocument) { registry.unregister(document.id, document: document) }

    private func time(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    private func ink(_ strokes: Int) -> PKDrawing {
        PKDrawing(strokes: (0..<strokes).map { dot(at: CGPoint(x: 60 + CGFloat($0) * 20, y: 80)) })
    }

    /// Versions go by a time `minutes` after the start.
    private func save(_ document: NotebookDocument, at minutes: Double, file: StaticString = #filePath, line: UInt = #line) async {
        let now = time(minutes)
        document.historyClock = { now }
        let saved = await document.flush()
        XCTAssertTrue(saved, file: file, line: line)
    }

    private func write(_ strokes: Int, on page: UUID, in document: NotebookDocument, at minutes: Double,
                       file: StaticString = #filePath, line: UInt = #line) async {
        _ = await document.ink(page)
        document.canvasDidChangeInk(page, to: ink(strokes))
        await save(document, at: minutes, file: file, line: line)
    }

    private func strokes(onDisk page: UUID, of id: UUID, in root: StorageRoot) async -> Int {
        guard case .ink(let drawing, _) = await NotebookPackage(root: root, id: id).readInk(page) else { return 0 }
        return drawing.strokes.count
    }

    /// How many strokes `page` has in each version, newest first. Every version has to read whole.
    private func strokes(inVersionsOf id: UUID, page: UUID, in store: LibraryStore) async throws -> [Int] {
        var counts: [Int] = []
        for version in try await store.versions(of: id) {
            let contents = try await store.version(version.id, of: id)
            for each in contents.manifest.pages { _ = try contents.drawing(each.id) }
            counts.append(try contents.drawing(page).strokes.count)
        }
        return counts
    }

    private func manifest(of id: UUID, in root: StorageRoot) async throws -> NotebookManifest {
        try await NotebookPackage(root: root, id: id).readManifest().manifest
    }

    private func manifestData(of id: UUID, in root: StorageRoot) throws -> Data {
        try Data(contentsOf: NotebookPackage(root: root, id: id).manifestURL)
    }

    private func arriving(_ root: StorageRoot) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.arriving.path(percentEncoded: false))) ?? []
    }

    private func refusal(_ work: @MainActor () async throws -> Void) async -> HistoryError? {
        do {
            try await work()
            return nil
        } catch {
            return error as? HistoryError
        }
    }

    // MARK: Restoring

    func testRestoringBringsAnOpenNotebookBackAndLeavesItsFilingAlone() async throws {
        let store = try makeStore(), old = try await makeNotebook("Lecture", pages: 3, in: store), id = old.id, package = old.package
        let pages = old.pages.map(\.id)
        let cover = CoverSpec(style: .print, cloth: .moss, inks: (.pink, .teal), seed: 7)
        let pictureData = Data("picture".utf8), audioData = Data("audio".utf8)
        let picture = try await package.writeAsset(pictureData, ext: "png"), audio = try await package.writeAsset(audioData, ext: "m4a")
        let recording = RecordingEntry(id: UUID(), file: audio, createdAt: .now, duration: 4)
        old.updateCover(cover)
        old.addRecording(recording)
        old.updateItems(onPage: pages[1], actionName: "Add Picture") {
            $0.append(PageItem(content: .image(file: picture), center: CGPoint(x: 100, y: 100), size: CGSize(width: 80, height: 60)))
        }
        await write(3, on: pages[0], in: old, at: 0)

        old.removePages([pages[0]])
        old.movePage(from: 1, to: 0)
        old.updateItems(onPage: pages[1], actionName: "Delete Picture") { $0.removeAll() }
        old.removeRecording(recording.id)
        old.rename("Lecture, spoiled")
        old.updateCover(CoverSpec(style: .cloth, cloth: .navy, inks: (.blue, .black), seed: 8))
        await write(1, on: pages[2], in: old, at: 1)
        await old.collectGarbage()
        let wanted = try await store.versions(of: id)
        XCTAssertEqual(wanted.first?.title, "Lecture")

        // Filed and studied since: none of it goes back.
        let record = try XCTUnwrap(store.record(id)), folder = try XCTUnwrap(store.createFolder(name: "Term 2", cloth: .jade))
        store.move([record], to: folder)
        store.setTags(["Exam"], for: [record])
        store.setFavorite(true, for: [record])
        store.setLocked(true, for: [record])
        NotebookLock.shared.keepOpen(id)
        addTeardownBlock { @MainActor in NotebookLock.shared.lock(id) }
        await save(old, at: 2)
        try CardFiles.write(CardFiles.Deck(cards: [Flashcard(front: CardSide(text: "Q"), back: CardSide(text: "A"))]), to: package.url)

        let reopen = expectation(forNotification: .divitReopenNotebook, object: nil) { ($0.object as? UUID) == id }
        try await store.restoreVersion(try XCTUnwrap(wanted.first?.id), of: id, now: time(3))
        await fulfillment(of: [reopen], timeout: 60)
        XCTAssertTrue(old.isSetAside)
        XCTAssertNil(registry.document(for: id), "its editor lets go of the one it had")

        let document = try await open(id, in: store)
        XCTAssertEqual(document.title, "Lecture")
        XCTAssertEqual(document.manifest.cover, cover)
        XCTAssertEqual(document.pages.map(\.id), pages)
        var held: [Int] = []
        for page in pages { held.append(await document.ink(page).strokes.count) }
        XCTAssertEqual(held, [3, 0, 0])
        XCTAssertEqual(document.pages[1].items.map(\.assetFile), [picture])
        XCTAssertEqual(document.manifest.recordings.map(\.id), [recording.id])
        XCTAssertEqual(try Data(contentsOf: document.package.assetURL(picture)), pictureData)
        XCTAssertEqual(try Data(contentsOf: document.package.assetURL(audio)), audioData)

        let filed = document.manifest.library
        XCTAssertEqual(filed.folderID, folder.id)
        XCTAssertEqual(filed.tags, ["Exam"])
        XCTAssertTrue(filed.isFavorite)
        XCTAssertTrue(filed.isLocked)
        XCTAssertEqual(CardFiles.read(package.url).cards.count, 1)
        let now = try XCTUnwrap(store.record(id))
        XCTAssertEqual(now.title, "Lecture", "and the library shows it")
        XCTAssertEqual(now.pageCount, 3)
        XCTAssertTrue(now.isLocked)
        XCTAssertEqual(arriving(store.root), [])
    }

    func testRestoringKeepsStrokesNotYetSavedInTheNewestVersion() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, page = document.pages[0].id
        await write(1, on: page, in: document, at: 0)
        await write(2, on: page, in: document, at: 6)
        let before = try await store.versions(of: id)
        XCTAssertEqual(before.count, 2)

        let now = time(7)
        document.historyClock = { now }
        document.canvasDidChangeInk(page, to: ink(5))
        XCTAssertTrue(document.hasUnsavedChanges)
        try await store.restoreVersion(before[0].id, of: id, now: now)
        let restored = await strokes(onDisk: page, of: id, in: store.root)
        XCTAssertEqual(restored, 1)
        let after = try await store.versions(of: id)
        XCTAssertEqual(after.first?.reason, .restore)
        let held = try await strokes(inVersionsOf: id, page: page, in: store)
        XCTAssertEqual(held, [5, 1, 0])

        try await store.restoreVersion(try XCTUnwrap(after.first?.id), of: id, now: time(8))
        let back = await strokes(onDisk: page, of: id, in: store.root)
        XCTAssertEqual(back, 5, "so a restore can itself be taken back")
    }

    func testARestoreThatCannotKeepTheCurrentStateChangesNothing() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, page = document.pages[0].id
        await write(1, on: page, in: document, at: 0)
        await write(2, on: page, in: document, at: 6)
        await write(3, on: page, in: document, at: 7)
        let versions = try await store.versions(of: id), manifest = try manifestData(of: id, in: store.root)

        // What is kept can still be read, and nothing can be added.
        let history = store.root.history.appending(path: id.uuidString).path(percentEncoded: false)
        func allowWriting(_ allowed: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: allowed ? 0o755 : 0o555], ofItemAtPath: history)
        }
        try allowWriting(false)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: history) }
        let refused = await refusal { try await store.restoreVersion(versions[0].id, of: id, now: self.time(8)) }
        XCTAssertEqual(refused, .notKept)
        XCTAssertEqual(try manifestData(of: id, in: store.root), manifest)
        let kept = await strokes(onDisk: page, of: id, in: store.root)
        XCTAssertEqual(kept, 3)
        let after = try await store.versions(of: id)
        XCTAssertEqual(after, versions)
        let held = try await strokes(inVersionsOf: id, page: page, in: store)
        XCTAssertEqual(held, [1, 0])
        XCTAssertEqual(arriving(store.root), [])

        try allowWriting(true)
        try await store.restoreVersion(versions[0].id, of: id, now: time(9))
        let restored = await strokes(onDisk: page, of: id, in: store.root)
        XCTAssertEqual(restored, 1, "and it works once there is room")
    }

    func testAVersionThatIsGoneLeavesTheNotebookOpen() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id
        await write(1, on: document.pages[0].id, in: document, at: 0)
        let refused = await refusal { try await store.restoreVersion(UUID(), of: id) }
        XCTAssertEqual(refused, .missing)
        XCTAssertFalse(document.isSetAside)
        XCTAssertTrue(registry.document(for: id) === document)
    }

    func testRestoringKeepsARecordingStillBeingMade() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, page = document.pages[0].id
        await write(1, on: page, in: document, at: 0)
        close(document)
        let package = NotebookPackage(root: store.root, id: id)
        let audio = try await package.writeAsset(Data("audio".utf8), ext: "m4a")
        var entry = RecordingEntry(id: UUID(), file: audio, createdAt: .now, duration: 0)
        entry.device = "another iPad"
        let unfinished = entry
        _ = try await package.updateManifest { $0.unfinishedRecordings = [unfinished] }

        let version = try await store.versions(of: id).last
        try await store.restoreVersion(try XCTUnwrap(version?.id), of: id, now: time(1))
        let restored = try await manifest(of: id, in: store.root)
        XCTAssertEqual(restored.unfinishedRecordings.map(\.id), [unfinished.id], "no version holds it, so it would be lost")
        XCTAssertTrue(FileManager.default.fileExists(atPath: package.assetURL(audio).path(percentEncoded: false)))
        let held = await strokes(onDisk: page, of: id, in: store.root)
        XCTAssertEqual(held, 0)
    }

    // MARK: Cut short

    func testAnAppEndedWhileAVersionIsSavedLosesNothing() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, page = document.pages[0].id
        await write(1, on: page, in: document, at: 0)
        await write(2, on: page, in: document, at: 6)

        let ending = Ending(in: temporaryRoot(self).url)
        ending.watch(for: .beforeVersionRecord, in: store.root)
        defer { SaveInterruption.observe(nil) }
        await write(3, on: page, in: document, at: 12)
        XCTAssertTrue(ending.isCopied)
        SaveInterruption.observe(nil)
        close(document)

        let next = try makeStore(ending.root), opened = try await open(id, in: next)
        XCTAssertEqual(opened.pages.map(\.id), document.pages.map(\.id))
        XCTAssertTrue(opened.notices.isEmpty)
        let shown = await opened.ink(page).strokes.count
        XCTAssertEqual(shown, 2, "as it was last saved")
        let held = try await strokes(inVersionsOf: id, page: page, in: next)
        XCTAssertEqual(held, [1, 0])
        await write(4, on: page, in: opened, at: 13)
        let later = try await strokes(inVersionsOf: id, page: page, in: next)
        XCTAssertEqual(later, [2, 1, 0], "and the files it left are no hindrance")
    }

    func testAnAppEndedJustBeforeARestoreIsSwappedInLosesNothing() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, page = document.pages[0].id
        await write(1, on: page, in: document, at: 0)
        await write(2, on: page, in: document, at: 6)
        await write(3, on: page, in: document, at: 7)
        let versions = try await store.versions(of: id)

        let ending = Ending(in: temporaryRoot(self).url)
        ending.watch(for: .beforeRestoreSwap, in: store.root)
        defer { SaveInterruption.observe(nil) }
        try await store.restoreVersion(versions[0].id, of: id, now: time(8))
        XCTAssertTrue(ending.isCopied)
        SaveInterruption.observe(nil)

        XCTAssertEqual(arriving(ending.root).count, 1, "the restored notebook waits beside the library")
        LibrarySync.sweepArriving(root: ending.root, untouchedSince: .now)
        XCTAssertEqual(arriving(ending.root), [], "and the next launch clears it away")
        let next = try makeStore(ending.root), opened = try await open(id, in: next)
        XCTAssertEqual(opened.pages.map(\.id), document.pages.map(\.id))
        XCTAssertTrue(opened.notices.isEmpty)
        let shown = await opened.ink(page).strokes.count
        XCTAssertEqual(shown, 3, "as it was last saved")
        let held = try await strokes(inVersionsOf: id, page: page, in: next)
        XCTAssertEqual(held, [3, 1, 0])
    }

    // MARK: A notebook of its own

    func testAVersionBecomesANotebookOfItsOwn() async throws {
        let store = try makeStore(), document = try await makeNotebook("Diary", in: store), id = document.id, page = document.pages[0].id
        let pages = document.pages.map(\.id), pictureData = Data("picture".utf8)
        let picture = try await document.package.writeAsset(pictureData, ext: "png")
        document.updateItems(onPage: pages[1], actionName: "Add Picture") {
            $0.append(PageItem(content: .image(file: picture), center: CGPoint(x: 100, y: 100), size: CGSize(width: 80, height: 60)))
        }
        await write(2, on: page, in: document, at: 0)
        document.removePages([pages[1]])
        await write(4, on: page, in: document, at: 1)
        await document.collectGarbage()
        close(document)
        let record = try XCTUnwrap(store.record(id)), version = try await store.versions(of: id)[0]
        store.setFavorite(true, for: [record])
        store.setDailyJournal(id)
        await store.finishWriting(id)
        let unlocked = try await store.makeNotebook(fromVersion: version.id, of: id)
        XCTAssertEqual(store.record(unlocked)?.isLocked, false)

        store.setLocked(true, for: [record])
        await store.finishWriting(id)
        NotebookLock.shared.keepOpen(id)
        addTeardownBlock { @MainActor in NotebookLock.shared.lock(id) }
        let original = try manifestData(of: id, in: store.root), before = try await store.versions(of: id)
        let made = try await store.makeNotebook(fromVersion: version.id, of: id)
        XCTAssertEqual(Set([id, unlocked, made]).count, 3)

        let copy = try await manifest(of: made, in: store.root), package = NotebookPackage(root: store.root, id: made)
        XCTAssertEqual(copy.id, made)
        XCTAssertEqual(copy.title, "Diary (earlier version)")
        XCTAssertEqual(copy.pages.map(\.id), pages)
        XCTAssertEqual(copy.pages[1].items.map(\.assetFile), [picture])
        XCTAssertEqual(try Data(contentsOf: package.assetURL(picture)), pictureData)
        let held = await strokes(onDisk: page, of: made, in: store.root)
        XCTAssertEqual(held, 2)
        XCTAssertTrue(copy.library.isLocked)
        XCTAssertFalse(copy.library.isFavorite || copy.library.isJournal)
        XCTAssertEqual(store.record(made)?.title, "Diary (earlier version)")
        XCTAssertEqual(store.record(made)?.isLocked, true)
        let asked = await refusal { _ = try await store.versions(of: made) }
        XCTAssertEqual(asked, .locked, "opening the original doesn't open the copy")

        XCTAssertEqual(try manifestData(of: id, in: store.root), original)
        let now = await strokes(onDisk: page, of: id, in: store.root), after = try await store.versions(of: id)
        XCTAssertEqual(now, 4)
        XCTAssertEqual(after, before)
        XCTAssertEqual(store.dailyJournal?.id, id)
    }

    // MARK: Sync

    func testARestoredNotebookReachesAnotherDevice() async throws {
        let store = try makeStore(), document = try await makeNotebook(in: store), id = document.id, page = document.pages[0].id
        let cloud = CloudFolder(url: temporaryRoot(self).url), other = temporaryRoot(self)
        await write(1, on: page, in: document, at: 0)
        document.removePages([document.pages[1].id])
        await write(2, on: page, in: document, at: 6)
        close(document)
        _ = try await LibrarySync.run(root: store.root, cloud: cloud)
        _ = try await LibrarySync.run(root: other, cloud: cloud)
        let synced = await strokes(onDisk: page, of: id, in: other)
        XCTAssertEqual(synced, 2)

        // Even by a clock that has been put back an hour since.
        let version = try await store.versions(of: id)[0]
        try await store.restoreVersion(version.id, of: id, now: time(-60))
        let sent = try await LibrarySync.run(root: store.root, cloud: cloud)
        XCTAssertEqual(sent.pushed, [id])
        XCTAssertEqual(sent.conflictCopies, [])
        let received = try await LibrarySync.run(root: other, cloud: cloud)
        XCTAssertEqual(received.pulled, [id])
        XCTAssertEqual(received.conflictCopies, [])
        let restored = try await manifest(of: id, in: store.root), arrived = try await manifest(of: id, in: other)
        XCTAssertEqual(arrived.pages.map(\.id), restored.pages.map(\.id))
        XCTAssertEqual(arrived.pages.count, 2)
        let held = await strokes(onDisk: page, of: id, in: other)
        XCTAssertEqual(held, 1)
        XCTAssertEqual(other.packageIDs(), [id])
    }
}
