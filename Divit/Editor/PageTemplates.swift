import Foundation
import PencilKit

extension NotebookDocument {
    /// Saves a page's paper and size as a template, with its ink only when `keepInk` is set, to the shelf of the notebook's
    /// own storage root. Nothing else on the page is copied.
    @discardableResult
    func saveTemplate(fromPage pageID: UUID, named name: String, keepInk: Bool) async throws -> PageTemplate {
        guard let page = pages.first(where: { $0.id == pageID }) else { throw PageTemplate.Failure.unsupportedPage }
        guard !page.isBoard else { throw PageTemplate.Failure.whiteboard }
        guard PageTemplate.isPageSize(page.size) else { throw PageTemplate.Failure.unsupportedPage }
        // Strokes alone, without the history PencilKit may keep in a drawing.
        let kept: PKDrawing? = if keepInk { PKDrawing(strokes: await ink(pageID).strokes) } else { nil }
        let package = package
        return try await Task.detached(priority: .userInitiated) {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines).orUntitled
            let template = PageTemplate(name: name, paper: try PageTemplate.Paper(of: page, in: package), size: page.size, ink: kept)
            try TemplateShelf.save(template, to: package.root)
            return template
        }.value
    }

    /// A page on the template's paper, which the notebook keeps its own copy of. It is marked as the user's own paper, so the
    /// next page continues it and search leaves its words alone.
    fileprivate func newPage(from template: PageTemplate) async throws -> NotebookPage {
        switch template.paper {
        case .pattern(let pattern, let color):
            NotebookPage(background: .template(pattern), paperColor: color, size: template.size)
        case .file(let data, let ext):
            try await keepCopy(of: data, ext: ext, id: template.id.uuidString, size: template.size).page()
        }
    }
}

extension PageTemplate.Paper {
    /// The paper of a notebook's page. Of a PDF it takes only the page shown, so no others are shared with it.
    fileprivate init(of page: NotebookPage, in package: NotebookPackage) throws {
        let paper: Self? = switch page.background {
        case .template(let raw):
            if let pattern = PaperTemplate(rawValue: raw), let color = PaperColor(rawValue: page.paperColorRaw) { .pattern(pattern, color) } else { nil }
        case .pdf(let file, let index):
            (try? PaperShelf.sheet(index + 1, of: package.assetURL(file))).map { .file($0, ext: "pdf") }
        case .image(let file):
            (try? Data(contentsOf: package.assetURL(file))).map { .file($0, ext: (file as NSString).pathExtension.lowercased()) }
        case .unknown:
            nil
        }
        guard let paper, paper.opens else { throw PageTemplate.Failure.unsupportedPage }
        self = paper
    }
}

extension EditorSession {
    /// Inserts a page made from the template after `index` and makes it current. One undo step.
    func addPage(after index: Int, saved template: PageTemplate) async throws {
        guard !document.isReadOnly else { return }
        let page = try await document.newPage(from: template)
        let position = min(max(index + 1, 0), document.pages.count)
        document.insertPages([page], at: position, ink: template.ink.map { [page.id: $0] } ?? [:])
        go(to: position)
    }
}
