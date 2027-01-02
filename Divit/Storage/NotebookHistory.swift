import Foundation
import os

/// The earlier versions and the deleted pages of one notebook, in `History/<notebook id>/`. They are outside the
/// package, so a sync, a backup and an export never carry them, and a sync that swaps the package in whole can't take
/// them away.
///
/// ```
/// <version id>.json        one small record for each version
/// manifests/<hash>.json    the manifests the records name
/// deleted/<page id>.json   one record for each deleted page, with the page itself
/// ink/<hash>.pkdrawing     the ink those manifests and pages name, once however many share it
/// assets/<name>            their PDFs, pictures, recordings and transcripts, under the names they have in the package
/// ```
///
/// The record goes last, so a save cut short leaves only files nothing names. Everything here reads and writes files,
/// so none of it is for the main thread.
struct NotebookHistory: Sendable {
    /// Five minutes, less the five seconds an edit may wait for its save (`NotebookDocument.maxSaveLatency`).
    static let interval: TimeInterval = 5 * 60 - 5

    /// How long a deleted page can be put back.
    static let pageLifetime: TimeInterval = 30 * 24 * 3600

    private static let log = Logger(category: "history")
    /// Held for every change to history, as a save and a sync reach a notebook through packages of their own.
    private static let lock = NSLock()

    private struct Record: Codable {
        let version: NotebookVersion
        /// Counts up with each version, so a clock set back never puts a new one behind an old one.
        let number: Int
        let modifiedAt: Date
        /// The hash that names its manifest.
        let manifest: String
    }

    private struct PageRecord: Codable {
        /// Counts up with each deleted page, for the same reason.
        let number: Int
        let deleted: DeletedPage
    }

    let id: UUID
    private let root: StorageRoot
    private let package: NotebookPackage

    init(root: StorageRoot, id: UUID) {
        self.id = id
        self.root = root
        package = NotebookPackage(root: root, id: id)
    }

    private var directory: URL { root.history.appending(path: id.uuidString, directoryHint: .isDirectory) }
    private var manifestsDirectory: URL { directory.appending(path: "manifests", directoryHint: .isDirectory) }
    private var deletedDirectory: URL { directory.appending(path: "deleted", directoryHint: .isDirectory) }
    private var inkDirectory: URL { directory.appending(path: "ink", directoryHint: .isDirectory) }
    private var assetsDirectory: URL { directory.appending(path: "assets", directoryHint: .isDirectory) }

    private func recordURL(_ version: UUID) -> URL { directory.appending(path: "\(version.uuidString).json") }
    private func manifestURL(_ hash: String) -> URL { manifestsDirectory.appending(path: "\(hash).json") }
    func inkURL(_ hash: String) -> URL { inkDirectory.appending(path: "\(hash).pkdrawing") }
    func assetURL(_ file: String) -> URL { assetsDirectory.appending(path: file) }

    // MARK: Reading

    /// Newest first.
    func versions() throws -> [NotebookVersion] { try records().map(\.version) }

    func contents(of version: UUID) throws -> VersionContents {
        guard Self.exists(recordURL(version)) else { throw HistoryError.missing }
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: recordURL(version)))
        var manifest = try ManifestCodec.decode(Data(contentsOf: manifestURL(record.manifest)), fallbackID: id).manifest
        manifest.modifiedAt = record.modifiedAt
        return VersionContents(manifest: manifest, history: self)
    }

    /// Newest first. A record that can't be read is left out, and stays where it is.
    private func records() throws -> [Record] {
        try Self.read(Record.self, in: directory).sorted { ($0.number, $0.version.savedAt) > ($1.number, $1.version.savedAt) }
    }

    /// Last deleted first.
    private func pageRecords() throws -> [PageRecord] {
        try Self.read(PageRecord.self, in: deletedDirectory).sorted { $0.number > $1.number }
    }

    private static func read<Value: Decodable>(_ type: Value.Type, in directory: URL) throws -> [Value] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        return files.filter { $0.pathExtension == "json" }
            .compactMap { file in (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(type, from: $0) } }
    }

    /// The pages that can still be put back, last deleted first. `pages` are the notebook's own where it is open; the
    /// ones on disk count where it isn't.
    func deletedPages(missingFrom pages: [NotebookPage]?, at now: Date) throws -> [DeletedPage] {
        let pages = try pages ?? ManifestCodec.decode(Data(contentsOf: package.manifestURL), fallbackID: id).manifest.pages
        let records = try pageRecords()
        // A page deleted again that couldn't be kept since is not what its record says.
        let leftOut = Set(pages.map(\.id) + waitingPages(besides: records).map(\.id))
        return records.map(\.deleted).filter { !leftOut.contains($0.id) && now.timeIntervalSince($0.deletedAt) < Self.pageLifetime }
    }

    // MARK: Saving

    /// Keeps the notebook as it is on disk before a save puts `next` in its place: always when that takes pages out or
    /// moves the notebook to Recently Deleted, and otherwise when something in it changes and the last version is old enough.
    func saveVersion(before next: NotebookManifest, changingInk: Bool, at now: Date) throws {
        guard let current = try current() else { return }
        let staying = Set(next.pages.map(\.id))
        let removesPages = !current.pages.allSatisfy { staying.contains($0.id) }
        let isTrashed = current.library.deletedAt == nil && next.library.deletedAt != nil
        if removesPages || isTrashed {
            try save(current, for: .delete, at: now)
        } else if changingInk || current.versionContent != next.versionContent {
            try save(current, for: .editing, at: now)
        }
    }

    /// Keeps the notebook as it is on disk, before something other than a save changes it.
    func saveVersion(for reason: NotebookVersion.Reason, at now: Date) throws {
        guard let current = try current() else { return }
        try save(current, for: reason, at: now)
    }

    /// The same, for a change that must not go ahead without it. A full disk is told apart, as it is the user's to put right.
    func requireVersion(for reason: NotebookVersion.Reason, at now: Date) throws {
        do {
            // Their files are in the package, which is about to be replaced.
            guard try keepPages() else { throw HistoryError.notKept }
            try saveVersion(for: reason, at: now)
        } catch {
            Self.log.error("no version of \(id) could be saved: \(error.localizedDescription)")
            if (error as NSError).isOutOfSpace { throw error }
            throw HistoryError.notKept
        }
    }

    /// The manifest on disk. Nil where no version is kept: there is none, a newer Divit saved it, or the notebook is
    /// still being put together.
    private func current() throws -> NotebookManifest? {
        guard root.keepsHistory, Self.exists(package.manifestURL) else { return nil }
        // Not the time of reading for one without a date, or it would differ from itself each time.
        let manifest = try ManifestCodec.decode(Data(contentsOf: package.manifestURL), fallbackID: id, fallbackDate: .distantPast).manifest
        return manifest.isNewerThanSupported ? nil : manifest
    }

    private func save(_ current: NotebookManifest, for reason: NotebookVersion.Reason, at now: Date) throws {
        try Self.lock.withLock {
            let last = try records().first
            // A last version from long after now was saved under a clock since put right.
            if reason == .editing, let last, abs(now.timeIntervalSince(last.version.savedAt)) < Self.interval { return }

            var manifest = current
            var ink: [String: URL] = [:]
            for index in manifest.pages.indices {
                if let file = try inkFile(of: &manifest.pages[index]), let hash = manifest.pages[index].inkHash { ink[hash] = file }
            }
            let content = manifest.versionContent, data = try content.serialized(pretty: false), hash = NotebookPackage.hash(data)
            guard hash != last?.manifest else { return }

            try makeDirectories()
            for (hash, file) in ink { try keep(file, at: inkURL(hash)) }
            for file in try Self.assets(in: package.assetsDirectory, namedIn: content) { try keep(file, at: assetURL(file.lastPathComponent)) }
            if !Self.exists(manifestURL(hash)) { try data.write(to: manifestURL(hash), options: .atomic) }
            #if DEBUG
            SaveInterruption.reached(.beforeVersionRecord, package: package.url)
            #endif
            let version = NotebookVersion(id: UUID(), notebookID: id, savedAt: now, reason: reason, title: manifest.title, pageCount: manifest.pages.count)
            let record = Record(version: version, number: (last?.number ?? 0) + 1, modifiedAt: manifest.modifiedAt, manifest: hash)
            try JSONEncoder().encode(record).write(to: recordURL(version.id), options: .atomic)
        }
    }

    /// The page's ink in the package, nil when it has none there. The page takes its hash, read anew as a save cut short
    /// leaves ink newer than the manifest says.
    private func inkFile(of page: inout NotebookPage) throws -> URL? {
        let file = package.inkURL(page.id)
        if Self.exists(file) {
            page.inkHash = try NotebookPackage.hash(Data(contentsOf: file, options: .mappedIfSafe))
            return file
        }
        if let hash = page.inkHash, !Self.exists(inkURL(hash)) { page.inkHash = nil }
        return nil
    }

    private static func assets(in directory: URL, namedIn content: JSONValue) throws -> [URL] {
        guard exists(directory) else { return [] }
        let names = NotebookPackage.strings(in: content)
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { names.contains($0.lastPathComponent) || names.contains("assets/\($0.lastPathComponent)") }
    }

    /// Copies a file in under a name that says what it holds, so one already there is the same. On an iPad's file system
    /// the copy takes no room until the notebook changes or drops its own.
    private func keep(_ file: URL, at target: URL) throws {
        guard !Self.exists(target) else { return }
        let fileManager = FileManager.default
        let part = directory.appending(path: "\(UUID().uuidString).part")
        do {
            try fileManager.copyItem(at: file, to: part)
            try fileManager.moveItem(at: part, to: target)
        } catch {
            try? fileManager.removeItem(at: part)
            throw error
        }
    }

    /// The iPad's own backup leaves history out: it would count files shared with the notebooks a second time.
    private func makeDirectories() throws {
        for directory in [manifestsDirectory, deletedDirectory, inkDirectory, assetsDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var history = root.history
        try? history.setResourceValues(excluded)
    }

    // MARK: Deleted pages

    /// Keeps the pages a save takes out, whose files are still in the package, and any that couldn't be kept before.
    /// While they can't be, they are noted in the package, whose clean-up then leaves its files alone. Returns whether
    /// every one is kept, and throws only when they can't even be noted.
    @discardableResult
    func keepPages(_ removed: [DeletedPage] = []) throws -> Bool {
        let hasWaiting = Self.exists(package.removedPagesURL)
        guard root.keepsHistory else { return !hasWaiting }
        guard hasWaiting || !removed.isEmpty else { return true }
        return try Self.lock.withLock {
            let again = Set(removed.map(\.id))
            do {
                var records = try pageRecords()
                for deleted in waitingPages(besides: records).filter({ !again.contains($0.id) }) + removed {
                    let record = try keep(deleted, after: records)
                    records.insert(record, at: 0)
                }
            } catch {
                Self.log.error("deleted pages of \(id) couldn't be kept: \(error.localizedDescription)")
                let waiting = waitingPages(besides: []).filter { !again.contains($0.id) } + removed
                try JSONEncoder().encode(waiting).write(to: package.removedPagesURL, options: .atomic)
                return false
            }
            if hasWaiting { try? FileManager.default.removeItem(at: package.removedPagesURL) }
            return true
        }
    }

    /// The pages noted in the package, without those that do have a record.
    private func waitingPages(besides records: [PageRecord]) -> [DeletedPage] {
        let noted = (try? Data(contentsOf: package.removedPagesURL)).flatMap { try? JSONDecoder().decode([DeletedPage].self, from: $0) } ?? []
        guard !noted.isEmpty else { return [] }
        let kept = Dictionary(records.map { ($0.deleted.id, $0.deleted.deletedAt) }, uniquingKeysWith: { first, _ in first })
        return noted.filter { kept[$0.id] != $0.deletedAt }
    }

    private func keep(_ deleted: DeletedPage, after records: [PageRecord]) throws -> PageRecord {
        var page = deleted.page
        let ink = try inkFile(of: &page)
        // Pages deleted before it get their places in its order too, so neighbours can come back in any order.
        var order = deleted.order, known = Set(order)
        for earlier in records.map(\.deleted) where known.insert(earlier.id).inserted {
            order.insert(earlier.id, at: earlier.place(in: order))
        }
        let kept = DeletedPage(page: page, deletedAt: deleted.deletedAt, order: order, recordings: deleted.recordings)

        try makeDirectories()
        if let ink, let hash = page.inkHash { try keep(ink, at: inkURL(hash)) }
        for file in try Self.assets(in: package.assetsDirectory, namedIn: kept.content) { try keep(file, at: assetURL(file.lastPathComponent)) }
        let record = PageRecord(number: (records.first?.number ?? 0) + 1, deleted: kept)
        try JSONEncoder().encode(record).write(to: deletedDirectory.appending(path: "\(page.id.uuidString).json"), options: .atomic)
        return record
    }

    /// Gives the notebook's package a deleted page's files again. Ink still there is left as it is.
    func putFiles(of deleted: DeletedPage) throws {
        let hash = (try? Data(contentsOf: package.inkURL(deleted.id), options: .mappedIfSafe)).map(NotebookPackage.hash)
        if hash != deleted.page.inkHash { try copyInk(of: deleted.page, to: package) }
        try copyAssets(namedIn: deleted.content, to: package)
    }

    // MARK: Restoring

    /// Puts a version in the notebook's place and returns its manifest as written. The notebook is put together beside
    /// the library, what is here is saved as a version, and only then is it swapped in whole, so stopping anywhere
    /// leaves it as it was. Filing, flashcards and recordings still being made stay as they are now. The notebook has
    /// to be in hand (`DocumentRegistry.takeOpen`), with nothing else writing to it.
    @concurrent
    func restore(_ contents: VersionContents, at now: Date) async throws -> NotebookManifest {
        guard Self.exists(package.manifestURL) else { throw HistoryError.missing }
        guard let replaced = try current() else { throw HistoryError.readOnly }
        let fileManager = FileManager.default
        let staging = StorageRoot(url: root.staging(id), keepsHistory: false), staged = NotebookPackage(root: staging, id: id)
        defer { try? fileManager.removeItem(at: staging.url) }
        try fileManager.createDirectory(at: staging.library, withIntermediateDirectories: true)
        // Starting from what is here keeps the flashcards, and files this build can't read.
        try fileManager.copyItem(at: package.url, to: staged.url)

        var manifest = contents.manifest
        manifest.library = replaced.library
        manifest.unfinishedRecordings = replaced.unfinishedRecordings
        // Later than what it replaces even by a clock that runs behind, or a sync would undo the restore. Two dates a
        // sync takes for the same can be 2 ms apart.
        manifest.modifiedAt = max(now, replaced.modifiedAt.addingTimeInterval(0.01))
        manifest = try await fill(staged, from: contents, as: manifest)
        await staged.collectGarbage(keeping: manifest)

        try requireVersion(for: .restore, at: now)
        #if DEBUG
        SaveInterruption.reached(.beforeRestoreSwap, package: package.url)
        #endif
        _ = try fileManager.replaceItemAt(package.url, withItemAt: staged.url)
        return manifest
    }

    /// Gives a package being put together beside the library the files of a version, and `manifest`, which is the
    /// version's own but for its ID, title, dates and filing. Returns the manifest as written.
    @concurrent
    func fill(_ staged: NotebookPackage, from contents: VersionContents, as manifest: NotebookManifest) async throws -> NotebookManifest {
        for page in manifest.pages { try copyInk(of: page, to: staged) }
        try copyAssets(namedIn: contents.manifest.versionContent, to: staged)
        let written = try await staged.writeManifest(manifest)
        for recording in written.recordings {
            if let transcript = recording.transcriptFile { try await staged.restoreTranscriptText(recording.id, from: transcript) }
        }
        return written
    }

    private func copyInk(of page: NotebookPage, to target: NotebookPackage) throws {
        let fileManager = FileManager.default, ink = target.inkURL(page.id)
        try fileManager.createDirectory(at: target.inkDirectory, withIntermediateDirectories: true)
        if Self.exists(ink) { try fileManager.removeItem(at: ink) }
        if let hash = page.inkHash { try fileManager.copyItem(at: inkURL(hash), to: ink) }
    }

    private func copyAssets(namedIn content: JSONValue, to target: NotebookPackage) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: target.assetsDirectory, withIntermediateDirectories: true)
        for file in try Self.assets(in: assetsDirectory, namedIn: content) {
            let asset = target.assetURL(file.lastPathComponent)
            if !Self.exists(asset) { try fileManager.copyItem(at: file, to: asset) }
        }
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
}
