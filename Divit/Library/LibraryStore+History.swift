import Foundation

/// A notebook's earlier versions, kept behind the same lock as the notebook.
extension LibraryStore {
    /// Newest first. Saves an open notebook first.
    func versions(of notebook: UUID) async throws -> [NotebookVersion] {
        let history = try await unlockedHistory(of: notebook)
        return try await Task.detached(priority: .userInitiated) { try history.versions() }.value
    }

    func version(_ id: UUID, of notebook: UUID) async throws -> VersionContents {
        let history = try await unlockedHistory(of: notebook)
        return try await Task.detached(priority: .userInitiated) { try history.contents(of: id) }.value
    }

    /// Puts an earlier version in the notebook's place, with the notebook as it is now saved as a version first. An open
    /// notebook is opened again by its editor, as after a sync. How it is filed and its flashcards stay as they are.
    func restoreVersion(_ id: UUID, of notebook: UUID, now: Date = .now) async throws {
        let contents = try await version(id, of: notebook), registry = DocumentRegistry.shared
        guard record(notebook)?.isReadOnly != true else { throw HistoryError.readOnly }
        // A sync that has the notebook in hand finishes first, as for any change made here.
        await registry.whenReleased(notebook)
        // What can't be written to the notebook can't be kept as a version either.
        guard registry.document(for: notebook)?.saveFailureReason == nil else { throw HistoryError.notKept }
        guard registry.takeOpen(notebook) else { throw HistoryError.busy }
        // A sync would take a notebook already in hand. It leaves one the library is changing.
        registry.willChange(notebook)
        defer {
            registry.didChange(notebook)
            registry.release(notebook)
        }
        let manifest = try await contents.history.restore(contents, at: now)
        // A page drawn while the notebook was being swapped may show it as it was.
        PageThumbnailer.forget()
        index(manifest)
        indexHandwriting(package: NotebookPackage(root: root, id: notebook), pages: manifest.pages)
    }

    /// Adds an earlier version to the library as a notebook of its own, filed beside the original and locked if that is.
    /// The original is left as it is. Returns the new notebook's ID.
    @discardableResult
    func makeNotebook(fromVersion id: UUID, of notebook: UUID) async throws -> UUID {
        let contents = try await version(id, of: notebook)
        guard var library = await filing(of: notebook) else { throw HistoryError.missing }
        library.isFavorite = false
        library.isJournal = false
        library.deletedAt = nil
        library.lastOpenedAt = nil
        library.currentPage = 0
        let newID = UUID()
        var manifest = contents.manifest
        manifest.id = newID
        manifest.title = String(localized: "\(manifest.title) (earlier version)")
        manifest.createdAt = .now
        manifest.modifiedAt = manifest.createdAt
        manifest.library = library
        let made = manifest
        let written = try await assemble(newID) { try await contents.history.fill($0, from: contents, as: made) }
        index(written)
        indexHandwriting(package: NotebookPackage(root: root, id: newID), pages: written.pages)
        return newID
    }

    /// The only way to a notebook's history from the library. Today's lock covers versions from before it too.
    private func unlockedHistory(of id: UUID) async throws -> NotebookHistory {
        await DocumentRegistry.shared.document(for: id)?.flush()
        await finishWriting(id)
        guard let filed = await filing(of: id) else { throw HistoryError.missing }
        guard !filed.isLocked || NotebookLock.shared.isUnlocked(id) else { throw HistoryError.locked }
        return NotebookHistory(root: root, id: id)
    }

    /// How a notebook is filed, nil when there is none. Either the index or the file saying it is locked is enough,
    /// since a sync can leave the index behind.
    private func filing(of id: UUID) async -> LibraryState? {
        let package = root.package(id)
        let filed = await Task.detached(priority: .userInitiated) { LibrarySync.filing(ofPackage: package) }.value
        let record = record(id)
        guard record != nil || filed != nil else { return nil }
        var library = filed ?? LibraryState()
        if record?.isLocked == true { library.isLocked = true }
        return library
    }
}
