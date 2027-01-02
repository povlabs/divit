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

    /// The only way to a notebook's history from the library. Today's lock covers versions from before it too, and either
    /// the index or the file saying so is enough, since a sync can leave the index behind.
    private func unlockedHistory(of id: UUID) async throws -> NotebookHistory {
        await DocumentRegistry.shared.document(for: id)?.flush()
        await finishWriting(id)
        let package = root.package(id)
        let filing = await Task.detached(priority: .userInitiated) { LibrarySync.filing(ofPackage: package) }.value
        let record = record(id)
        guard record != nil || filing != nil else { throw HistoryError.missing }
        let isLocked = record?.isLocked == true || filing?.isLocked == true
        guard !isLocked || NotebookLock.shared.isUnlocked(id) else { throw HistoryError.locked }
        return NotebookHistory(root: root, id: id)
    }
}
