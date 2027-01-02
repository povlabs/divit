import Foundation

/// One template as a file to send: what the shelf keeps, without the ID it has on this iPad. It comes in as a pending
/// template, so nothing is added before the person says so.
enum TemplateFile {
    static let fileExtension = TemplateShelf.fileExtension

    /// One temporary file named after the template, for the share sheet.
    static func export(_ template: PageTemplate) throws -> URL {
        try ExportFolder.make(.export) { directory in
            let url = directory.appending(path: NotebookExporter.fileName(template.name, extension: fileExtension))
            try template.encoded(keepingID: false).write(to: url, options: .atomic)
            return url
        }
    }

    /// Reads and checks the file. Adds nothing. Throws PageTemplate.Failure.
    static func open(_ url: URL) throws -> PendingTemplate {
        try PendingTemplate(PageTemplate.decode(read(url)))
    }

    private static func read(_ url: URL) throws -> Data {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        // File providers may need to download or finish writing the file before it can be read.
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { granted in
            result = Result { try Data(contentsOf: granted) }
        }
        do {
            guard let result else { throw (coordinationError as Error?) ?? CocoaError(.fileReadUnknown) }
            return try result.get()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            throw PageTemplate.Failure.missing
        } catch {
            throw PageTemplate.Failure.damaged
        }
    }
}

/// A template from a file, for a preview, until the person adds it.
struct PendingTemplate: Sendable {
    /// Under a new ID whatever the file says, so adding it never replaces a template already there.
    let template: PageTemplate

    fileprivate init(_ read: PageTemplate) {
        template = PageTemplate(name: read.name, paper: read.paper, size: read.size, ink: read.ink)
    }

    /// Adding the same pending template again adds nothing more.
    @discardableResult
    func add(to root: StorageRoot) throws -> PageTemplate {
        do {
            return try TemplateShelf.read(template.id, in: root)
        } catch PageTemplate.Failure.missing {
            try TemplateShelf.save(template, to: root)
            return template
        }
    }
}
