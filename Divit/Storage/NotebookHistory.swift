import Foundation
import os

/// The earlier versions of one notebook, in `History/<notebook id>/`. They are outside the package, so a sync, a backup
/// and an export never carry them, and a sync that swaps the package in whole can't take them away.
///
/// ```
/// <version id>.json        one small record for each version
/// manifests/<hash>.json    the manifests the records name
/// ink/<hash>.pkdrawing     the ink those manifests name, once however many versions share it
/// assets/<name>            their PDFs, pictures, recordings and transcripts, under the names they have in the package
/// ```
///
/// The record goes last, so a save cut short leaves only files nothing names. Everything here reads and writes files,
/// so none of it is for the main thread.
struct NotebookHistory: Sendable {
    /// Five minutes, less the five seconds an edit may wait for its save (`NotebookDocument.maxSaveLatency`).
    static let interval: TimeInterval = 5 * 60 - 5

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
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        return files.filter { $0.pathExtension == "json" }
            .compactMap { file in (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) } }
            .sorted { ($0.number, $0.version.savedAt) > ($1.number, $1.version.savedAt) }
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
                let file = package.inkURL(manifest.pages[index].id)
                if Self.exists(file) {
                    // Hashed anew, as a save cut short leaves ink newer than the manifest says.
                    let hash = try NotebookPackage.hash(Data(contentsOf: file, options: .mappedIfSafe))
                    manifest.pages[index].inkHash = hash
                    ink[hash] = file
                } else if let hash = manifest.pages[index].inkHash, !Self.exists(inkURL(hash)) {
                    manifest.pages[index].inkHash = nil
                }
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
        for directory in [manifestsDirectory, inkDirectory, assetsDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var history = root.history
        try? history.setResourceValues(excluded)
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
        let fileManager = FileManager.default
        for directory in [staged.inkDirectory, staged.assetsDirectory] {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for page in manifest.pages {
            let ink = staged.inkURL(page.id)
            if Self.exists(ink) { try fileManager.removeItem(at: ink) }
            if let hash = page.inkHash { try fileManager.copyItem(at: inkURL(hash), to: ink) }
        }
        for file in try Self.assets(in: assetsDirectory, namedIn: contents.manifest.versionContent) {
            let asset = staged.assetURL(file.lastPathComponent)
            if !Self.exists(asset) { try fileManager.copyItem(at: file, to: asset) }
        }
        let written = try await staged.writeManifest(manifest)
        for recording in written.recordings {
            if let transcript = recording.transcriptFile { try await staged.restoreTranscriptText(recording.id, from: transcript) }
        }
        return written
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
}
