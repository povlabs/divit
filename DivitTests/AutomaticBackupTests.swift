import XCTest
import SwiftData
import PencilKit
import os
@testable import Divit

/// A backup password kept in memory, where the app uses the Keychain.
private final class SavedPassword: BackupPasswordKeeping {
    private let saved: OSAllocatedUnfairLock<String?>

    init(_ password: String? = nil) { saved = OSAllocatedUnfairLock(initialState: password) }

    func password() -> String? { saved.withLock { $0 } }
    func setPassword(_ password: String?) throws { saved.withLock { $0 = password } }
}

/// How the copy into the chosen folder goes. A test changes it between backups.
private final class Copying: Sendable {
    typealias Way = @Sendable (URL, URL) throws -> Void

    static let whole: Way = { try FileManager.default.copyItem(at: $0, to: $1) }
    /// Part of the file arrives and nothing says so.
    static let short: Way = { try Data(contentsOf: $0).dropLast(20).write(to: $1) }
    /// Part of the file arrives, and then there is no room.
    static let full: Way = {
        try Copying.short($0, $1)
        throw CocoaError(.fileWriteOutOfSpace)
    }

    private let way = OSAllocatedUnfairLock<Way>(initialState: Copying.whole)

    func use(_ next: @escaping Way) { way.withLock { $0 = next } }
    func callAsFunction(_ from: URL, _ to: URL) throws {
        let way = way.withLock { $0 }
        try way(from, to)
    }
}

/// Backing up by itself into a chosen folder: when it runs, what it removes, and what a failure leaves.
@MainActor
final class AutomaticBackupTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private let paper = PageDefaults(template: .grid, paperColor: .white, pageSize: .letter)

    private func makeLibrary(password: String? = nil) throws -> LibraryStore {
        let schema = LibraryIndex.schema
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        containers.append(container)
        let store = LibraryStore(root: temporaryRoot(self), context: container.mainContext, defaults: try XCTUnwrap(UserDefaults(suiteName: makeSuite())))
        store.backupPassword = SavedPassword(password)
        return store
    }

    private func makeSuite() -> String {
        let suite = "divit-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return suite
    }

    @discardableResult
    private func makeNotebook(_ title: String, in store: LibraryStore) async throws -> UUID {
        let manifest = NotebookManifest(title: title, defaults: paper, pages: [paper.newPage()])
        let package = NotebookPackage(root: store.root, id: manifest.id)
        try await package.create(manifest)
        let ink = PKDrawing(strokes: [stroke(from: CGPoint(x: 40, y: 40), to: CGPoint(x: 200, y: 90))])
        store.index(try await package.write(SaveSnapshot(manifest: manifest, ink: [manifest.pages[0].id: ink])).manifest)
        return manifest.id
    }

    /// Noon, so many days and hours after a fixed day.
    private func day(_ day: Int, hour: Double = 0) throws -> Date {
        let calendar = Calendar.current
        let first = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 3, day: 1, hour: 12)))
        return try XCTUnwrap(calendar.date(byAdding: .day, value: day, to: first)).addingTimeInterval(hour * 3600)
    }

    /// Every file in a folder by its name, hidden ones included.
    private func files(in folder: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) {
            files[name] = try Data(contentsOf: folder.appending(path: name))
        }
        return files
    }

    private func makeBackup(_ library: LibraryStore, suite: String? = nil, copying: Copying = Copying(), ownStorage: [URL] = []) throws -> AutomaticBackup {
        AutomaticBackup(library: library, defaults: try XCTUnwrap(UserDefaults(suiteName: suite ?? makeSuite())), ownStorage: ownStorage,
                        copy: { try copying($0, $1) })
    }

    func testTheFirstCheckPutsTheWholeLibraryInTheFolder() async throws {
        let library = try makeLibrary(), folder = temporaryRoot(self).url
        let ids = [try await makeNotebook("Mechanics", in: library), try await makeNotebook("Recipes", in: library)]
        let backup = try makeBackup(library)
        try backup.chooseFolder(folder)
        XCTAssertFalse(backup.isOn, "choosing a folder doesn't turn it on")
        try backup.turnOn()

        let made = await backup.backUpIfDue(now: try day(0))
        let file = try XCTUnwrap(made)
        XCTAssertEqual(try files(in: folder).keys.sorted(), [file.lastPathComponent])
        XCTAssertEqual(backup.lastGood, try day(0))
        XCTAssertNil(backup.lastFailure)

        let fresh = try makeLibrary()
        let summary = try await fresh.restoreBackup(from: file)
        XCTAssertEqual(summary.added, 2)
        XCTAssertEqual(Set(fresh.root.packageIDs()), Set(ids))
    }

    func testOneGoodBackupIsEnoughForADay() async throws {
        let folder = temporaryRoot(self).url
        let backup = try makeBackup(try makeLibrary())
        try backup.chooseFolder(folder)
        try backup.turnOn()
        await backup.backUpIfDue(now: try day(0))
        let again = await backup.backUpIfDue(now: try day(0, hour: 5))
        XCTAssertNil(again)
        XCTAssertEqual(try files(in: folder).count, 1)
        // Less than a day later, and still the next day.
        let next = await backup.backUpIfDue(now: try day(1, hour: -11))
        XCTAssertNotNil(next)
        XCTAssertEqual(try files(in: folder).count, 2)
    }

    func testItCantBeTurnedOnWithoutAFolder() async throws {
        let backup = try makeBackup(try makeLibrary())
        XCTAssertThrowsError(try backup.turnOn()) { XCTAssertEqual($0 as? AutomaticBackup.FolderProblem, .notChosen) }
        XCTAssertFalse(backup.isOn)
        let checked = await backup.backUpIfDue(now: try day(0))
        XCTAssertNil(checked)
        XCTAssertNil(backup.lastFailure, "nothing was tried")

        let asked = await backup.backUpNow(now: try day(0))
        XCTAssertNil(asked)
        XCTAssertEqual(backup.lastFailure, AutomaticBackup.Failed(reason: .noFolder, date: try day(0)))
    }

    func testWhileOffOnlyABackupAskedForIsMade() async throws {
        let folder = temporaryRoot(self).url
        let backup = try makeBackup(try makeLibrary())
        try backup.chooseFolder(folder)
        let checked = await backup.backUpIfDue(now: try day(0))
        XCTAssertNil(checked)
        XCTAssertEqual(try files(in: folder).count, 0)
        let asked = await backup.backUpNow(now: try day(0))
        XCTAssertEqual(try files(in: folder).keys.sorted(), [try XCTUnwrap(asked).lastPathComponent])
    }

    func testAFolderInsideTheAppIsRefused() throws {
        let app = temporaryRoot(self).url, outside = temporaryRoot(self).url, good = temporaryRoot(self).url
        let inside = app.appending(path: "Backups", directoryHint: .isDirectory), link = outside.appending(path: "Link")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: inside)
        let backup = try makeBackup(try makeLibrary(), ownStorage: [app])
        try backup.chooseFolder(good)
        try backup.turnOn()
        for folder in [app, inside, link] {
            XCTAssertThrowsError(try backup.chooseFolder(folder)) { XCTAssertEqual($0 as? AutomaticBackup.FolderProblem, .insideApp) }
        }
        XCTAssertThrowsError(try backup.chooseFolder(outside.appending(path: "Nowhere"))) {
            XCTAssertEqual($0 as? AutomaticBackup.FolderProblem, .unreachable)
        }
        XCTAssertEqual(backup.folder?.lastPathComponent, good.lastPathComponent)
        XCTAssertTrue(backup.isOn)
        XCTAssertFalse(AutomaticBackup.appStorage.isEmpty)
    }

    func testTwoRequestsAtOnceShareOneBackup() async throws {
        let folder = temporaryRoot(self).url
        let backup = try makeBackup(try makeLibrary())
        try backup.chooseFolder(folder)
        let now = try day(0)
        async let first = backup.backUpNow(now: now)
        async let second = backup.backUpNow(now: now)
        let made = await [first, second]
        XCTAssertNotNil(made[0])
        XCTAssertEqual(made[0], made[1])
        XCTAssertEqual(try files(in: folder).count, 1)
    }

    func testTheNewestOfEachOfTheLastSevenDaysIsKept() async throws {
        let folder = temporaryRoot(self).url
        let backup = try makeBackup(try makeLibrary())
        try backup.chooseFolder(folder)
        var made: [String] = []
        for now in try (0..<9).map({ try day($0) }) + [day(8, hour: 2)] {
            let file = await backup.backUpNow(now: now)
            made.append(try XCTUnwrap(file).lastPathComponent)
        }
        XCTAssertEqual(Set(try files(in: folder).keys), Set(made[2...7] + made[9...9]))
    }

    func testOnlyItsOwnBackupsAreEverRemoved() async throws {
        let library = try makeLibrary(), folder = temporaryRoot(self).url
        let backup = try makeBackup(library), otherPad = try makeBackup(try makeLibrary())
        try backup.chooseFolder(folder)
        try otherPad.chooseFolder(folder)

        let first = await backup.backUpNow(now: try day(0))
        let renamed = folder.appending(path: "Before the exam.divitbackup")
        try FileManager.default.moveItem(at: try XCTUnwrap(first), to: renamed)
        let other = await otherPad.backUpNow(now: try day(1))
        let manual = try await library.makeBackup()
        addTeardownBlock { try? FileManager.default.removeItem(at: manual.deletingLastPathComponent()) }
        try FileManager.default.copyItem(at: manual, to: folder.appending(path: manual.lastPathComponent))
        try Data("milk".utf8).write(to: folder.appending(path: "Shopping.txt"))
        let before = try files(in: folder)
        XCTAssertEqual(before.count, 4)

        var made: [String] = []
        for number in 1...9 {
            let file = await backup.backUpNow(now: try day(number))
            made.append(try XCTUnwrap(file).lastPathComponent)
        }
        XCTAssertNotEqual(made.first, other?.lastPathComponent, "a name in use is never taken")
        let after = try files(in: folder)
        for (name, data) in before { XCTAssertEqual(after[name], data, name) }
        XCTAssertEqual(Set(after.keys), Set(before.keys).union(made.suffix(7)))
    }

    func testAClockSetBackDoesntCostTheNewestBackup() async throws {
        let folder = temporaryRoot(self).url
        let backup = try makeBackup(try makeLibrary())
        try backup.chooseFolder(folder)
        try backup.turnOn()
        for number in 0..<7 { await backup.backUpNow(now: try day(number)) }
        let made = await backup.backUpIfDue(now: try day(-24))
        let name = try XCTUnwrap(made).lastPathComponent
        XCTAssertNotNil(try files(in: folder)[name])
        XCTAssertEqual(try files(in: folder).count, 8)
    }

    func testTheLastGoodTimeAndTheLastFailureOutliveARelaunch() async throws {
        let library = try makeLibrary(), folder = temporaryRoot(self).url, suite = makeSuite(), copying = Copying()
        let backup = try makeBackup(library, suite: suite, copying: copying)
        try backup.chooseFolder(folder)
        try backup.turnOn()
        await backup.backUpNow(now: try day(0))
        copying.use(Copying.full)
        await backup.backUpNow(now: try day(1))

        let next = try makeBackup(library, suite: suite)
        XCTAssertEqual(next.lastGood, try day(0))
        XCTAssertEqual(next.lastFailure, AutomaticBackup.Failed(reason: .noRoom, date: try day(1)))
        XCTAssertTrue(next.isOn)
        XCTAssertEqual(next.folder?.lastPathComponent, folder.lastPathComponent)
        // A later success leaves the failure to be read.
        await next.backUpNow(now: try day(2))
        XCTAssertEqual(next.lastGood, try day(2))
        XCTAssertEqual(next.lastFailure?.date, try day(1))
    }

    func testAFullDiskOrADamagedCopyLeavesEarlierBackupsWhole() async throws {
        let folder = temporaryRoot(self).url, copying = Copying()
        let backup = try makeBackup(try makeLibrary(), copying: copying)
        try backup.chooseFolder(folder)
        await backup.backUpNow(now: try day(0))
        let before = try files(in: folder)
        XCTAssertEqual(before.count, 1)

        for (way, reason) in [(Copying.full, .noRoom), (Copying.short, .unverified)] as [(Copying.Way, AutomaticBackup.Reason)] {
            copying.use(way)
            let made = await backup.backUpNow(now: try day(1))
            XCTAssertNil(made)
            XCTAssertEqual(backup.lastFailure, AutomaticBackup.Failed(reason: reason, date: try day(1)))
            XCTAssertEqual(try files(in: folder), before, "\(reason)")
            XCTAssertEqual(backup.lastGood, try day(0))
        }
    }

    func testADeletedFolderIsReportedAndNotMadeAgain() async throws {
        let folder = temporaryRoot(self).url
        let backup = try makeBackup(try makeLibrary())
        try backup.chooseFolder(folder)
        try FileManager.default.removeItem(at: folder)
        let made = await backup.backUpNow(now: try day(0))
        XCTAssertNil(made)
        XCTAssertEqual(backup.lastFailure?.reason, .folderLost)
        XCTAssertNil(backup.folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))
    }

    func testAFolderLostDuringTheCopyIsReportedAsLost() async throws {
        let folder = temporaryRoot(self).url, copying = Copying()
        let backup = try makeBackup(try makeLibrary(), copying: copying)
        try backup.chooseFolder(folder)
        copying.use { from, to in
            try FileManager.default.removeItem(at: folder)
            try Copying.whole(from, to)
        }
        await backup.backUpNow(now: try day(0))
        XCTAssertEqual(backup.lastFailure?.reason, .folderLost)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))
    }

    /// The app ends halfway through a copy: what it had saved and written by then is put back for a second start.
    func testAnInterruptedBackupIsReportedAndClearedAway() async throws {
        let library = try makeLibrary(), folder = temporaryRoot(self).url, aside = temporaryRoot(self).url
        let suite = makeSuite(), nextSuite = makeSuite(), copying = Copying()
        let backup = try makeBackup(library, suite: suite, copying: copying)
        try backup.chooseFolder(folder)
        await backup.backUpNow(now: try day(0))
        let good = try files(in: folder)

        let key = SettingsKey.automaticBackup
        copying.use { from, to in
            try Copying.short(from, to)
            try FileManager.default.copyItem(at: to, to: aside.appending(path: to.lastPathComponent))
            UserDefaults(suiteName: nextSuite)?.set(UserDefaults(suiteName: suite)?.data(forKey: key), forKey: key)
            throw CocoaError(.userCancelled)
        }
        await backup.backUpNow(now: try day(1))
        let partial = try XCTUnwrap(try files(in: aside).keys.first)
        try FileManager.default.copyItem(at: aside.appending(path: partial), to: folder.appending(path: partial))

        let next = try makeBackup(library, suite: nextSuite)
        XCTAssertEqual(next.lastFailure, AutomaticBackup.Failed(reason: .interrupted, date: try day(1)))
        XCTAssertEqual(next.lastGood, try day(0))
        let made = await next.backUpNow(now: try day(2))
        let after = try files(in: folder)
        XCTAssertEqual(Set(after.keys), Set(good.keys).union([try XCTUnwrap(made).lastPathComponent]))
        for (name, data) in good { XCTAssertEqual(after[name], data) }
        XCTAssertEqual(try makeBackup(library, suite: nextSuite).lastFailure?.date, try day(1), "one that finished isn't reported as interrupted")
    }

    func testAFailureIsTriedAgainAfterAnHour() async throws {
        let folder = temporaryRoot(self).url, copying = Copying()
        let backup = try makeBackup(try makeLibrary(), copying: copying)
        try backup.chooseFolder(folder)
        try backup.turnOn()
        copying.use(Copying.full)
        await backup.backUpIfDue(now: try day(0))
        XCTAssertEqual(backup.lastFailure?.reason, .noRoom)
        copying.use(Copying.whole)
        let soon = await backup.backUpIfDue(now: try day(0, hour: 1.0 / 6))
        XCTAssertNil(soon)
        XCTAssertEqual(try files(in: folder).count, 0)
        let later = await backup.backUpIfDue(now: try day(0, hour: 2))
        XCTAssertNotNil(later)
        XCTAssertEqual(try files(in: folder).count, 1)
    }

    func testALockedNotebookIsSealed() async throws {
        let library = try makeLibrary(password: "tulip"), folder = temporaryRoot(self).url
        let notes = try await makeNotebook("Mechanics", in: library), diary = try await makeNotebook("Diary", in: library)
        _ = try await NotebookPackage(root: library.root, id: diary).updateLibraryState { $0.isLocked = true }
        let backup = try makeBackup(library)
        try backup.chooseFolder(folder)
        let made = await backup.backUpNow(now: try day(0))

        let fresh = try makeLibrary()
        let summary = try await fresh.restoreBackup(from: try XCTUnwrap(made))
        XCTAssertEqual(summary.sealed, 1)
        XCTAssertEqual(fresh.root.packageIDs(), [notes])

        try library.backupPassword.setPassword(nil)
        let unsealed = await backup.backUpNow(now: try day(1))
        XCTAssertNil(unsealed)
        XCTAssertEqual(backup.lastFailure?.reason, .needsPassword)
        XCTAssertEqual(try files(in: folder).count, 1)
    }

    func testTheReasonsReadInEveryLanguage() throws {
        let messages: [String.LocalizationValue] = [
            "Choose a folder for automatic backups first.",
            "The backup folder can't be reached. It may have been deleted, or its storage isn't available. Try again later or choose another folder.",
            "There isn't enough free space for the backup. Free some up, then try again.",
            "The backup was interrupted before it finished.",
            "Your latest changes couldn't be saved, so the backup would be missing them. Try again once they're saved.",
            "This folder belongs to Divit and would be deleted along with the app. Choose another one.",
        ]
        for code in ["de", "es", "fr", "zh-Hans", "zh-Hant"] {
            let bundle = try XCTUnwrap(Bundle.main.path(forResource: code, ofType: "lproj").flatMap(Bundle.init(path:)))
            for message in messages {
                let english = String(localized: message, bundle: .main, locale: Locale(identifier: "en"))
                XCTAssertNotEqual(String(localized: message, bundle: bundle, locale: Locale(identifier: code)), english, "\(code): \(english)")
            }
        }
    }
}
