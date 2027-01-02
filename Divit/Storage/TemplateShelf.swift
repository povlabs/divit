import Foundation

/// The user's saved templates, one file each in `Templates/`, named by its ID.
enum TemplateShelf {
    static let fileExtension = "divittemplate"

    static func url(_ id: UUID, in root: StorageRoot) -> URL {
        root.templates.appending(path: "\(id.uuidString).\(fileExtension)")
    }

    /// By name. Files that can't be read are left out and left alone.
    static func list(_ root: StorageRoot) -> [PageTemplate] {
        let files = (try? FileManager.default.contentsOfDirectory(at: root.templates, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { file -> PageTemplate? in
            guard file.pathExtension == fileExtension, let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { return nil }
            return try? read(id, in: root)
        }.sorted { a, b in
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id.uuidString < b.id.uuidString : order == .orderedAscending
        }
    }

    /// The file's name says which template it is, whatever ID is written inside.
    static func read(_ id: UUID, in root: StorageRoot) throws -> PageTemplate {
        let data: Data
        do {
            data = try Data(contentsOf: url(id, in: root))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            throw PageTemplate.Failure.missing
        }
        let read = try PageTemplate.decode(data)
        return PageTemplate(id: id, name: read.name, paper: read.paper, size: read.size, ink: read.ink)
    }

    /// Adds the template, or replaces the one with the same ID. A file there that can't be read is kept, and this throws why.
    static func save(_ template: PageTemplate, to root: StorageRoot) throws {
        do {
            _ = try read(template.id, in: root)
        } catch PageTemplate.Failure.missing {
            try FileManager.default.createDirectory(at: root.templates, withIntermediateDirectories: true)
        }
        try template.encoded().write(to: url(template.id, in: root), options: .atomic)
    }

    /// Pages made from the template keep their own copy.
    static func remove(_ id: UUID, in root: StorageRoot) {
        try? FileManager.default.removeItem(at: url(id, in: root))
    }
}

/// What a new page can be made on.
enum PaperChoice: Sendable {
    case template(PageTemplate)
    case paper(CustomPaper)
    case builtIn(PaperTemplate)

    /// The user's own first: saved templates, then paper added from a PDF or a picture, then the built-in papers by family.
    static func list(_ root: StorageRoot) -> [PaperChoice] {
        TemplateShelf.list(root).map(PaperChoice.template)
            + PaperShelf.list(root).map(PaperChoice.paper)
            + PaperFamily.allCases.flatMap(\.templates).map(PaperChoice.builtIn)
    }
}
