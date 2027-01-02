import UIKit
import Observation
import os

/// Backs the library up into a folder the person chose: by itself once a day when it is on, and whenever it is asked to.
/// Locked notebooks are sealed in these backups (`BackupSeal`). `BackupFolder` says which old ones are removed.
@MainActor
@Observable
final class AutomaticBackup {
    /// Why a backup failed. Kept as a code and worded when shown, so nothing of the library is in it.
    enum Reason: String, Codable, Sendable {
        case noFolder, folderLost, noRoom, interrupted, unsaved, needsPassword, unverified, notWritten

        /// Said in the app's language.
        var message: String {
            switch self {
            case .noFolder: String(localized: "Choose a folder for automatic backups first.")
            case .folderLost: String(localized: "The backup folder can't be reached. It may have been deleted, or its storage isn't available. Try again later or choose another folder.")
            case .noRoom: String(localized: "There isn't enough free space for the backup. Free some up, then try again.")
            case .interrupted: String(localized: "The backup was interrupted before it finished.")
            case .unsaved: String(localized: "Your latest changes couldn't be saved, so the backup would be missing them. Try again once they're saved.")
            case .needsPassword: LibraryBackup.Failure.needsBackupPassword.localizedDescription
            case .unverified: LibraryBackup.Failure.unverified.localizedDescription
            case .notWritten: LibraryBackup.Failure.archive.localizedDescription
            }
        }

        fileprivate init(_ error: any Error) {
            switch error {
            case FolderProblem.notChosen: self = .noFolder
            case is FolderProblem: self = .folderLost
            case LibraryBackup.Failure.noRoom: self = .noRoom
            case LibraryBackup.Failure.unsaved(_): self = .unsaved
            case LibraryBackup.Failure.needsBackupPassword: self = .needsPassword
            case LibraryBackup.Failure.unverified: self = .unverified
            default: self = (error as NSError).isOutOfSpace ? .noRoom : .notWritten
            }
        }
    }

    struct Failed: Codable, Equatable, Sendable {
        var reason: Reason
        var date: Date
    }

    enum FolderProblem: LocalizedError, Equatable {
        case notChosen, insideApp, unreachable

        var errorDescription: String? {
            switch self {
            case .notChosen: Reason.noFolder.message
            case .insideApp: String(localized: "This folder belongs to Divit and would be deleted along with the app. Choose another one.")
            case .unreachable: Reason.folderLost.message
            }
        }
    }

    /// What is kept between launches, saved as one setting. The switch belongs to the chosen folder, so it is never on without one.
    private struct Kept: Codable {
        struct Chosen: Codable {
            var folder: BackupFolder
            var isOn: Bool
        }

        var chosen: Chosen?
        var lastGood: Date?
        var lastFailure: Failed?
        /// When the backup under way began. Still here at the next start, that one never finished.
        var running: Date?
    }

    /// The app's container and its app group.
    static let appStorage: [URL] = [URL.homeDirectory, WidgetSnapshot.directory].compactMap { $0 }
    /// How long the daily check leaves it after a failure.
    private static let pause: TimeInterval = 60 * 60

    private var kept: Kept {
        didSet { save() }
    }
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let ownStorage: [URL]
    @ObservationIgnored private let copy: @Sendable (URL, URL) throws -> Void
    /// The backup under way, which a second request joins.
    @ObservationIgnored private var current: Task<URL?, Never>?
    @ObservationIgnored private let log = Logger(category: "backup")

    /// Reads what was kept, and notes a backup that never finished as interrupted.
    /// `ownStorage`: folders that can't be chosen. Tests pass their own, since their temporary folders are in the container.
    /// `copy`: puts the finished file at its temporary place in the chosen folder (from, to).
    init(library: LibraryStore, defaults: UserDefaults = .standard, ownStorage: [URL] = AutomaticBackup.appStorage,
         copy: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) {
        var kept = defaults.data(forKey: SettingsKey.automaticBackup).flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } ?? Kept()
        let unfinished = kept.running
        if let unfinished {
            kept.lastFailure = Failed(reason: .interrupted, date: unfinished)
            kept.running = nil
        }
        self.library = library
        self.defaults = defaults
        self.ownStorage = ownStorage
        self.copy = copy
        self.kept = kept
        if unfinished != nil { save() }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(kept) else { return }
        defaults.set(data, forKey: SettingsKey.automaticBackup)
    }

    // MARK: For the settings screen

    var isOn: Bool { kept.chosen?.isOn ?? false }
    /// The chosen folder, nil when none is chosen or it can't be found.
    var folder: URL? { try? kept.chosen?.folder.find().url }
    var lastGood: Date? { kept.lastGood }
    var lastFailure: Failed? { kept.lastFailure }

    /// Doesn't turn the daily backup on. Another folder than before starts with no backups of its own, and what is in
    /// the old one is left alone.
    func chooseFolder(_ url: URL) throws {
        let bookmark = try url.accessed { url -> Data in
            guard !ownStorage.contains(where: { url.isInside($0) }) else { throw FolderProblem.insideApp }
            guard url.isLiveFolder, let bookmark = try? url.bookmarkData() else { throw FolderProblem.unreachable }
            return bookmark
        }
        if let folder, folder.isSameFolder(as: url) {
            kept.chosen?.folder.bookmark = bookmark
        } else {
            kept.chosen = Kept.Chosen(folder: BackupFolder(bookmark: bookmark), isOn: isOn)
        }
    }

    func turnOn() throws {
        guard kept.chosen != nil else { throw FolderProblem.notChosen }
        kept.chosen?.isOn = true
    }

    func turnOff() { kept.chosen?.isOn = false }

    // MARK: Backing up

    /// The new backup in the folder, or nil when it failed; `lastFailure` says why. Asked for while one is under way, it
    /// waits for that one.
    @discardableResult
    func backUpNow(now: Date = .now) async -> URL? {
        if let current { return await current.value }
        let task = Task(priority: .utility) { () -> URL? in
            defer { current = nil }
            return await run(now: now)
        }
        current = task
        UIApplication.shared.withBackgroundTime("Back up library", priority: .utility) { _ = await task.value }
        return await task.value
    }

    /// The daily check. Nil when nothing was due or it failed.
    @discardableResult
    func backUpIfDue(now: Date = .now) async -> URL? {
        guard isOn, isDue(now) else { return nil }
        return await backUpNow(now: now)
    }

    private func isDue(_ now: Date) -> Bool {
        if let lastGood, Calendar.current.isDate(lastGood, inSameDayAs: now) { return false }
        guard let lastFailure else { return true }
        // A clock set back leaves a failure later than now, which is nothing to wait for.
        return !(0..<Self.pause).contains(now.timeIntervalSince(lastFailure.date))
    }

    private func run(now: Date) async -> URL? {
        kept.running = now
        do {
            let made = try await attempt(now: now)
            end { $0.lastGood = now }
            return made
        } catch {
            let reason = Reason(error)
            log.error("backup failed: \(reason.rawValue, privacy: .public)")
            end { $0.lastFailure = Failed(reason: reason, date: now) }
            return nil
        }
    }

    /// The mark goes and the outcome comes in one write, so a quit never leaves both or neither.
    private func end(_ note: (inout Kept) -> Void) {
        var kept = kept
        kept.running = nil
        note(&kept)
        self.kept = kept
    }

    private func attempt(now: Date) async throws -> URL {
        guard let chosen = kept.chosen?.folder else { throw FolderProblem.notChosen }
        // A lost folder is noticed before the whole library is written out for it.
        try await Task.detached(priority: .utility) { _ = try chosen.find() }.value
        let file = try await library.makeBackup(sealingLocked: true, priority: .utility)
        defer { ExportFolder.discard([file]) }

        var folder = chosen
        let partial = folder.nameUnfinished()
        keep(folder)
        let started = folder, copy = copy
        let (visited, placed) = await Task.detached(priority: .utility) { () -> (BackupFolder, Result<URL, any Error>) in
            var folder = started
            let placed = Result { try folder.add(file, through: partial, now: now, copy: copy) }
            return (folder, placed)
        }.value
        keep(visited)
        return try placed.get()
    }

    /// Unless another folder was chosen in the meantime.
    private func keep(_ folder: BackupFolder) {
        if kept.chosen?.folder.id == folder.id { kept.chosen?.folder = folder }
    }
}

/// The chosen folder and the backups this device put there. Only those are ever removed, and only while they still have
/// the name and size they were made with.
///
/// The rule: once a new backup is in place and checked, the newest backup of each of the 7 latest days that have one is
/// kept, and always the one just made. The rest go.
struct BackupFolder: Codable, Sendable {
    struct Backup: Codable, Sendable {
        var name: String
        var size: Int
        var date: Date

        /// False once it is gone, renamed or another size. One that can't be looked at right now still counts.
        func isIntact(in folder: URL) -> Bool {
            do {
                return try folder.appending(path: name).currentFileSize == size
            } catch {
                return ![CocoaError.Code.fileReadNoSuchFile, .fileNoSuchFile].contains((error as? CocoaError)?.code)
            }
        }
    }

    static let daysKept = 7

    private(set) var id = UUID()
    /// Finds the folder again after a relaunch, also when it was moved or renamed.
    var bookmark: Data
    /// In the order they were made.
    private(set) var backups: [Backup] = []
    /// Temporary files that may still be there, by their exact names.
    private(set) var unfinished: [String] = []

    init(bookmark: Data) { self.bookmark = bookmark }

    /// The name the next backup is copied in under. It is kept before the copy begins, so a quit can't orphan the file.
    mutating func nameUnfinished() -> String {
        let name = ".\(UUID().uuidString).part"
        unfinished.append(name)
        return name
    }

    /// Where the folder is now. One in the trash counts as lost.
    func find() throws -> (url: URL, isStale: Bool) {
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale),
              url.accessed({ $0.isLiveFolder }) else { throw AutomaticBackup.FolderProblem.unreachable }
        return (url, isStale)
    }

    /// Copies a finished backup in under `partial`, checks the copy, gives it its name, and then removes old ones.
    mutating func add(_ file: URL, through partial: String, now: Date, copy: (URL, URL) throws -> Void) throws -> URL {
        let (folder, isStale) = try find()
        return try folder.accessed { folder in
            if isStale, let renewed = try? folder.bookmarkData() { bookmark = renewed }
            // What an earlier backup left goes first, to make room.
            clearUnfinished(in: folder, except: partial)
            defer { clearUnfinished(in: folder) }
            do {
                let size = try file.currentFileSize
                let staged = folder.appending(path: partial)
                try coordinated(writing: staged) { staged in
                    try copy(file, staged)
                    guard FileManager.default.contentsEqual(atPath: file.path(percentEncoded: false), andPath: staged.path(percentEncoded: false)) else {
                        throw LibraryBackup.Failure.unverified
                    }
                }
                let placed = try Self.giveName(to: staged, in: folder, now: now)
                let name = placed.lastPathComponent
                backups.removeAll { $0.name == name }
                backups.append(Backup(name: name, size: size, date: now))
                removeOld(in: folder)
                return placed
            } catch {
                let isRefused = [CocoaError.Code.fileWriteNoPermission, .fileReadNoPermission].contains((error as? CocoaError)?.code)
                guard folder.isLiveFolder, !isRefused else { throw AutomaticBackup.FolderProblem.unreachable }
                throw error
            }
        }
    }

    /// Takes the first name that is free. Moving never replaces a file.
    private static func giveName(to staged: URL, in folder: URL, now: Date) throws -> URL {
        let plain = URL(filePath: "Automatic \(LibraryBackup.fileName(now: now))")
        let stem = plain.deletingPathExtension().lastPathComponent
        for number in 1..<100 {
            let target = folder.appending(path: "\(stem)\(number == 1 ? "" : " \(number)").\(plain.pathExtension)")
            do {
                try coordinated(writing: target) { try FileManager.default.moveItem(at: staged, to: $0) }
                return target
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// The names the rule keeps.
    static func kept(of backups: [Backup], calendar: Calendar = .current) -> Set<String> {
        let days = Dictionary(grouping: backups) { calendar.startOfDay(for: $0.date) }
        let latest = days.keys.sorted(by: >).prefix(daysKept)
        // Of two from the same moment, the one made last.
        let newest = latest.compactMap { day in days[day]?.reversed().max { $0.date < $1.date } }
        return Set((newest + backups.suffix(1)).map(\.name))
    }

    /// One that can't be removed stays on the list, and is tried again after the next backup.
    private mutating func removeOld(in folder: URL) {
        backups.removeAll { !$0.isIntact(in: folder) }
        let kept = Self.kept(of: backups)
        for backup in backups where !kept.contains(backup.name) {
            try? coordinated(writing: folder.appending(path: backup.name), options: .forDeleting) { file in
                guard try file.currentFileSize == backup.size else { return }
                try FileManager.default.removeItem(at: file)
            }
        }
        backups.removeAll { !$0.isIntact(in: folder) }
    }

    private mutating func clearUnfinished(in folder: URL, except current: String? = nil) {
        unfinished.removeAll { name in
            guard name != current else { return false }
            let file = folder.appending(path: name)
            guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { return true }
            return (try? coordinated(writing: file, options: .forDeleting) { try FileManager.default.removeItem(at: $0) }) != nil
        }
    }
}

private func coordinated(writing url: URL, options: NSFileCoordinator.WritingOptions = [], _ work: (URL) throws -> Void) throws {
    var refusal: NSError?
    var failure: (any Error)?
    NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &refusal) { granted in
        do { try work(granted) } catch { failure = error }
    }
    if let refusal { throw refusal }
    if let failure { throw failure }
}

private extension URL {
    /// Runs `work` with access to a folder outside the app.
    func accessed<T>(_ work: (URL) throws -> T) rethrows -> T {
        let scoped = startAccessingSecurityScopedResource()
        defer { if scoped { stopAccessingSecurityScopedResource() } }
        return try work(self)
    }

    /// Whether this is a folder that is there and not in the trash, which Files keeps in a folder of this name.
    var isLiveFolder: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path(percentEncoded: false), isDirectory: &isDirectory) && isDirectory.boolValue
            && !pathComponents.contains(".Trash")
    }

    /// Asked of the disk each time, where a URL remembers what it was told before.
    var currentFileSize: Int {
        get throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: path(percentEncoded: false))
            guard let size = (attributes[.size] as? NSNumber)?.intValue else { throw CocoaError(.fileReadUnknown) }
            return size
        }
    }

    func isInside(_ folder: URL) -> Bool { realParts.starts(with: folder.realParts) }

    func isSameFolder(as folder: URL) -> Bool { realParts == folder.realParts }

    /// The path once its links are followed. `/var` and `/private/var` are one place, and either can come back.
    private var realParts: [Substring] {
        let parts = resolvingSymlinksInPath().path(percentEncoded: false).split(separator: "/")
        return parts.first == "private" ? Array(parts.dropFirst()) : parts
    }
}
