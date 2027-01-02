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

/// A page taken out of a notebook, kept on this device by `NotebookHistory` so it can be put back.
struct DeletedPage: Sendable, Hashable, Identifiable {
    /// The page's own ID, which it keeps when it is put back.
    var id: UUID { page.id }
    let page: NotebookPage
    let deletedAt: Date
    /// The notebook's pages just before, this one among them.
    let order: [UUID]
    /// Those made while it was written on. One that doesn't say which pages it was for stays with the notebook.
    let recordings: [RecordingEntry]

    /// Where it goes among `pages`: after the nearest page that stood before it and is still there.
    func place(in pages: [UUID]) -> Int {
        for earlier in order.prefix(while: { $0 != id }).reversed() {
            if let index = pages.firstIndex(of: earlier) { return index + 1 }
        }
        return 0
    }

    /// Names every file it needs.
    var content: JSONValue { .array([ManifestCodec.encodePage(page)] + recordings.map(ManifestCodec.encodeRecording)) }
}

extension DeletedPage: Codable {
    private enum CodingKeys: String, CodingKey { case page, deletedAt, order, recordings }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let page = ManifestCodec.decodePage(try container.decode(JSONValue.self, forKey: .page)) else {
            throw DecodingError.dataCorruptedError(forKey: .page, in: container, debugDescription: "not a page")
        }
        self.page = page
        deletedAt = try container.decode(Date.self, forKey: .deletedAt)
        order = try container.decode([UUID].self, forKey: .order)
        recordings = try container.decode([JSONValue].self, forKey: .recordings).compactMap(ManifestCodec.decodeRecording)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ManifestCodec.encodePage(page), forKey: .page)
        try container.encode(deletedAt, forKey: .deletedAt)
        try container.encode(order, forKey: .order)
        try container.encode(recordings.map(ManifestCodec.encodeRecording), forKey: .recordings)
    }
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
    /// The pages named, as they are kept when they are taken out at `date`.
    func deleting(_ ids: Set<UUID>, at date: Date) -> [DeletedPage] {
        let order = pages.map(\.id)
        return pages.filter { ids.contains($0.id) }.map { page in
            DeletedPage(page: page, deletedAt: date, order: order,
                        recordings: recordings.filter { $0.inkedPages?.contains(page.id) == true })
        }
    }

    /// Puts a page back where it was, with those of its recordings that are gone, which are returned.
    @discardableResult
    mutating func putBack(_ deleted: DeletedPage) -> [RecordingEntry] {
        guard !pages.contains(where: { $0.id == deleted.id }) else { return [] }
        pages.insert(deleted.page, at: deleted.place(in: pages.map(\.id)))
        let here = Set(recordings.map(\.id)), back = deleted.recordings.filter { !here.contains($0.id) }
        recordings += back
        return back
    }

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
