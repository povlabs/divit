import Foundation
import PencilKit

/// A notebook as it was at one time, kept on this device by `NotebookHistory`.
struct NotebookVersion: Sendable, Hashable, Identifiable, Codable {
    /// What was about to change the notebook when the version was saved.
    enum Reason: String, Sendable, Codable { case editing, sync, restore, delete }

    let id: UUID
    let notebookID: UUID
    let savedAt: Date
    let reason: Reason
    let title: String
    let pageCount: Int
}

/// What a version holds, read from history's own files, so it stays whole whatever the notebook has dropped since.
struct VersionContents: Sendable {
    /// Without how the notebook was filed: a version doesn't keep that.
    let manifest: NotebookManifest
    let history: NotebookHistory

    /// An empty drawing for a page that had no ink.
    func drawing(_ pageID: UUID) throws -> PKDrawing {
        guard let page = manifest.pages.first(where: { $0.id == pageID }) else { throw HistoryError.missing }
        guard let hash = page.inkHash else { return PKDrawing() }
        return try NotebookPackage.decodeInk(Data(contentsOf: history.inkURL(hash)))
    }

    func assetURL(_ file: String) -> URL { history.assetURL(file) }
}

enum HistoryError: LocalizedError, Equatable {
    /// The notebook is locked and not unlocked.
    case locked
    /// There is no such notebook, version or deleted page.
    case missing
    /// The notebook is opening, closing or recording, or has a change still to be saved.
    case busy
    /// The notebook was saved by a newer version of Divit.
    case readOnly
    /// The notebook as it is now couldn't be saved as a version first.
    case notKept

    var errorDescription: String? {
        switch self {
        case .locked: String(localized: "This notebook is locked. Unlock it first.")
        case .missing: String(localized: "This is no longer kept on this device.")
        case .busy: String(localized: "This notebook is in use right now. Try again in a moment.")
        case .readOnly: PackageError.readOnly.errorDescription
        case .notKept: String(localized: "The notebook as it is now couldn't be kept as an earlier version, so nothing was changed.")
        }
    }
}

extension NotebookManifest {
    /// What a version keeps of a manifest, and what tells two versions apart: all but how the notebook is filed, its
    /// date and recordings still being made.
    var versionContent: JSONValue {
        var manifest = self
        manifest.unfinishedRecordings = []
        var content = ManifestCodec.encodeValue(manifest).objectValue ?? [:]
        content["library"] = nil
        content["modifiedAt"] = nil
        return .object(content)
    }
}
