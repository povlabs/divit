import XCTest
import PencilKit
@testable import Divit

/// A template sent as one file: what the file holds, and what opening and adding it does to the templates already there.
@MainActor
final class TemplateFileTests: XCTestCase {
    private func picture() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 60, height: 80), format: format).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 80))
        }
    }

    private func week(ink: PKDrawing? = nil) -> PageTemplate {
        PageTemplate(name: "Week", paper: .pattern(.grid, .sage), size: PageSize.a5.points, ink: ink)
    }

    private func drawing(_ count: Int) -> PKDrawing {
        PKDrawing(strokes: (0..<count).map { dot(at: CGPoint(x: 100, y: 100 + CGFloat($0) * 30)) })
    }

    /// The template's shared file, which goes when the test ends.
    private func share(_ template: PageTemplate) throws -> URL {
        let url = try TemplateFile.export(template)
        addTeardownBlock { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        return url
    }

    private func keys(_ url: URL) throws -> [String] {
        try XCTUnwrap(JSONValue.parse(Data(contentsOf: url)).objectValue).keys.sorted()
    }

    private func assertSame(_ template: PageTemplate, _ expected: PageTemplate, line: UInt = #line) {
        XCTAssertEqual(template.name, expected.name, line: line)
        XCTAssertEqual(template.paper, expected.paper, line: line)
        XCTAssertEqual(template.size, expected.size, line: line)
        XCTAssertEqual(template.ink?.strokes.count, expected.ink?.strokes.count, line: line)
    }

    private func assertFails(_ url: URL, _ expected: PageTemplate.Failure, _ message: String, line: UInt = #line) {
        XCTAssertThrowsError(try TemplateFile.open(url), message, line: line) {
            XCTAssertEqual($0 as? PageTemplate.Failure, expected, message, line: line)
        }
    }

    func testATemplateSavedWithoutInkIsSharedWithoutIt() async throws {
        let root = temporaryRoot(self)
        let page = NotebookPage.template(.dotted, color: .ivory, size: .a5)
        let manifest = NotebookManifest(title: "Diary", defaults: PageDefaults(template: .grid, paperColor: .white, pageSize: .letter), pages: [page])
        let package = NotebookPackage(root: root, id: manifest.id)
        try await package.create(manifest)
        _ = try await package.write(SaveSnapshot(manifest: manifest, ink: [page.id: drawing(2)]))
        let document = try await NotebookDocument.open(manifest.id, root: root)
        let ink = await document.ink(page.id)
        XCTAssertEqual(ink.strokes.count, 2, "the page has ink to leave out")
        let saved = try await document.saveTemplate(fromPage: page.id, named: "Dots", keepInk: false)

        let url = try share(saved)
        XCTAssertEqual(url.lastPathComponent, "Dots.divittemplate")
        let folder = url.deletingLastPathComponent().path(percentEncoded: false)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["Dots.divittemplate"])
        XCTAssertEqual(try keys(url), ["height", "name", "paper", "version", "width"], "no ink, and not the ID it has here")

        let opened = try TemplateFile.open(url).template
        assertSame(opened, saved)
        XCTAssertNil(opened.ink)
    }

    func testAPicturePaperAndKeptInkTravelInTheFile() throws {
        let template = PageTemplate(name: "Plan: 1/2", paper: .file(picture(), ext: "png"), size: PageSize.a4.points, ink: drawing(3))
        let url = try share(template)
        XCTAssertEqual(url.lastPathComponent, "Plan- 1-2.divittemplate")
        assertSame(try TemplateFile.open(url).template, template)
    }

    func testOpeningAFileAddsNothing() throws {
        let root = temporaryRoot(self)
        let mine = week()
        try TemplateShelf.save(mine, to: root)
        _ = try TemplateFile.open(share(mine))
        XCTAssertEqual(TemplateShelf.list(root).map(\.id), [mine.id])
    }

    func testAddingTwiceAddsOneAndLeavesTheOriginalAlone() throws {
        let root = temporaryRoot(self)
        let original = week(ink: drawing(1))
        try TemplateShelf.save(original, to: root)
        let before = try Data(contentsOf: TemplateShelf.url(original.id, in: root))

        // A file copied straight out of the folder still has its ID, which must not count.
        for file in [try share(original), TemplateShelf.url(original.id, in: root)] {
            let count = TemplateShelf.list(root).count
            let pending = try TemplateFile.open(file)
            let first = try pending.add(to: root), second = try pending.add(to: root)
            XCTAssertEqual(first.id, second.id)
            XCTAssertNotEqual(first.id, original.id)
            XCTAssertEqual(TemplateShelf.list(root).count, count + 1)
            assertSame(try TemplateShelf.read(first.id, in: root), original)
            XCTAssertEqual(try Data(contentsOf: TemplateShelf.url(original.id, in: root)), before)
        }
    }

    func testAddingAgainKeepsWhatWasChangedSince() throws {
        let root = temporaryRoot(self)
        let pending = try TemplateFile.open(share(week()))
        var added = try pending.add(to: root)
        added.name = "My week"
        try TemplateShelf.save(added, to: root)
        XCTAssertEqual(try pending.add(to: root).name, "My week")
        XCTAssertEqual(TemplateShelf.list(root).map(\.name), ["My week"])
    }

    func testADamagedOrNewerFileIsRefusedAndAddsNothing() throws {
        let root = temporaryRoot(self)
        let mine = week(ink: drawing(1))
        try TemplateShelf.save(mine, to: root)
        let url = try share(mine)
        let whole = try Data(contentsOf: url)

        try whole.prefix(whole.count / 2).write(to: url)
        assertFails(url, .damaged, "cut short")

        var object = try XCTUnwrap(JSONValue.parse(whole).objectValue)
        object["version"] = .number(Double(PageTemplate.currentVersion + 1))
        try JSONValue.object(object).serialized().write(to: url)
        assertFails(url, .newer, "a later version")

        try FileManager.default.removeItem(at: url)
        assertFails(url, .missing, "gone")
        XCTAssertEqual(TemplateShelf.list(root).map(\.id), [mine.id])
    }
}
