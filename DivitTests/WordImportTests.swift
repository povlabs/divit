import XCTest
import PDFKit
import SwiftData
@testable import Divit

/// A Word file comes from the system as one long page without some of its looks. They are put back, and it is divided.
@MainActor
final class WordImportTests: XCTestCase {
    private var container: ModelContainer?

    private func makeStore() throws -> LibraryStore {
        let schema = LibraryIndex.schema
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        self.container = container
        return LibraryStore(root: temporaryRoot(self), context: container.mainContext)
    }

    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = temporaryRoot(self).url.appending(path: name)
        try data.write(to: url)
        return url
    }

    private func prepare(_ name: String, _ data: Data, limits: OfficeLimits = .standard) async throws -> OfficeDraft {
        let draft = try await OfficeImport.prepare(file(name, data), limits: limits)
        addTeardownBlock { draft.discard() }
        return draft
    }

    /// As new files in Word have it: 11 points in the theme's font, and a style that draws a grid on a table.
    private static let styles = """
        <w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:asciiTheme="minorHAnsi" w:hAnsiTheme="minorHAnsi"/><w:sz w:val="22"/></w:rPr></w:rPrDefault></w:docDefaults>\
        <w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/></w:style>\
        <w:style w:type="table" w:default="1" w:styleId="TableNormal"><w:name w:val="Normal Table"/></w:style>\
        <w:style w:type="table" w:styleId="TableGrid"><w:name w:val="Table Grid"/><w:basedOn w:val="TableNormal"/>\
        <w:tblPr>\(borders("single"))</w:tblPr></w:style>\
        <w:style w:type="table" w:styleId="MyGrid"><w:name w:val="My Grid"/><w:basedOn w:val="TableGrid"/></w:style>
        """

    private static func borders(_ line: String) -> String {
        let sides = ["top", "left", "bottom", "right", "insideH", "insideV"].map { "<w:\($0) w:val=\"\(line)\" w:sz=\"4\" w:space=\"0\" w:color=\"000000\"/>" }
        return "<w:tblBorders>\(sides.joined())</w:tblBorders>"
    }

    private func word(_ body: String, notes: [String] = [], picture: Data? = nil, section: String = OfficeFixtures.section()) throws -> Data {
        try OfficeFixtures.word(body: body + section, styles: Self.styles, textFont: "Calibri", notes: notes, picture: picture)
    }

    private func paragraph(_ text: String) -> String { "<w:p><w:r><w:t>\(text)</w:t></w:r></w:p>" }

    private let pageBreak = "<w:p><w:r><w:br w:type=\"page\"/></w:r></w:p>"

    /// Two rows of two cells. `properties` go into the table's own.
    private func table(style: String? = nil, _ properties: String = "", cell: String) -> String {
        let name = style.map { "<w:tblStyle w:val=\"\($0)\"/>" } ?? ""
        let cell = "<w:tc><w:tcPr><w:tcW w:w=\"3000\" w:type=\"dxa\"/></w:tcPr>\(cell)</w:tc>"
        return """
            <w:tbl><w:tblPr>\(name)<w:tblW w:w="0" w:type="auto"/>\(properties)</w:tblPr>\
            <w:tblGrid><w:gridCol w:w="3000"/><w:gridCol w:w="3000"/></w:tblGrid>\(String(repeating: "<w:tr>\(cell)\(cell)</w:tr>", count: 2))</w:tbl>
            """
    }

    private func pages(_ pdf: URL) throws -> [PDFPage] {
        let document = try XCTUnwrap(PDFDocument(url: pdf))
        return (0..<document.pageCount).compactMap(document.page(at:))
    }

    /// The text of each page, on one line.
    private func texts(_ pages: [PDFPage]) -> [String] {
        pages.map { ($0.string ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    }

    /// Where the first `text` stands on the page, measured from its top left corner.
    private func place(of text: String, on page: PDFPage, file: StaticString = #filePath, line: UInt = #line) throws -> CGRect {
        let range = ((page.string ?? "") as NSString).range(of: text)
        let selection = range.length > 0 ? page.selection(for: range) : nil
        let box = try XCTUnwrap(selection, "\(text) isn't on the page", file: file, line: line).bounds(for: page)
        return CGRect(x: box.minX, y: page.bounds(for: .mediaBox).height - box.maxY, width: box.width, height: box.height)
    }

    /// A picture of a page, `scale` pixels to a point.
    private struct Pixels {
        let width: Int, height: Int
        private var bytes: [UInt8]

        @MainActor init(_ draft: OfficeDraft, page: Int, scale: CGFloat) async throws {
            let preview = await draft.preview(page: page, width: draft.pageSizes[page].width * scale)
            let picture = try XCTUnwrap(preview?.cgImage)
            let width = picture.width, height = picture.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            self.width = width
            self.height = height
            self.bytes = bytes
        }

        /// Red is enough: what the tests draw is white, black or blue.
        func isDark(_ x: Int, _ y: Int) -> Bool { bytes[(y * width + x) * 4] < 128 }

        /// The longest run of dark pixels in a row. Letters make only short ones.
        func longestRun(inRow y: Int) -> Int {
            var longest = 0, run = 0
            for x in 0..<width {
                run = isDark(x, y) ? run + 1 : 0
                longest = max(longest, run)
            }
            return longest
        }

        /// The smallest box around all that is dark.
        var inked: CGRect {
            var box = CGRect.null
            for y in 0..<height { for x in 0..<width where isDark(x, y) { box = box.union(CGRect(x: x, y: y, width: 1, height: 1)) } }
            return box
        }
    }

    // MARK: Text

    func testTextWithoutASizeOrFontTakesTheFilesOwn() async throws {
        let line = "Quite plain words in a handout", cell = "Words in a cell"
        let draft = try await prepare("Plain.docx", word(paragraph(line) + table(cell: paragraph(cell))))
        let page = try XCTUnwrap(pages(draft.pdf).first), font = try XCTUnwrap(UIFont(name: "HelveticaNeue", size: 11))
        for text in [line, cell] {
            let expected = (text as NSString).size(withAttributes: [.font: font]).width
            XCTAssertEqual(try place(of: text, on: page).width, expected, accuracy: 1, text)
        }
        XCTAssertEqual(draft.missingWords, [])
    }

    func testTheFilesOwnSizeAndFontAreRead() throws {
        func parts(_ styles: String, textFont: String? = nil) throws -> WordParts {
            try XCTUnwrap(OfficeFile.read(file("Fonts.docx", OfficeFixtures.word(body: "", styles: styles, textFont: textFont))).word)
        }
        func defaults(_ contents: String) -> String { "<w:docDefaults><w:rPrDefault><w:rPr>\(contents)</w:rPr></w:rPrDefault></w:docDefaults>" }
        let themed = try parts(Self.styles, textFont: "Aptos")
        XCTAssertEqual(themed.fontSize, 11)
        XCTAssertEqual(themed.fontName, "Aptos")
        let named = try parts(defaults("<w:rFonts w:ascii=\"Arial\"/><w:sz w:val=\"21\"/>"))
        XCTAssertEqual(named.fontSize, 10.5)
        XCTAssertEqual(named.fontName, "Arial")
        let none = try parts("")
        XCTAssertEqual(none.fontSize, 10, "Word's own when the file gives none")
        XCTAssertEqual(none.fontName, "Times New Roman")
    }

    func testThePaperAndMarginsAreThoseOfTheFirstSection() throws {
        func parts(_ body: String) throws -> WordParts { try XCTUnwrap(OfficeFile.read(file("Paper.docx", word(body, section: ""))).word) }
        let first = "<w:p><w:pPr>\(OfficeFixtures.section(width: 11_900, height: 16_800, margin: 1000))</w:pPr></w:p>"
        let two = try parts(first + OfficeFixtures.section(width: 16_800, height: 11_900, margin: 400))
        XCTAssertEqual(two.pageSize, CGSize(width: 595, height: 840))
        XCTAssertEqual(two.textArea, CGRect(x: 50, y: 50, width: 495, height: 740))
        let none = try parts("")
        XCTAssertEqual(none.pageSize, CGSize(width: 612, height: 792))
        XCTAssertEqual(none.textArea, CGRect(x: 72, y: 72, width: 468, height: 648))
        let noRoom = try parts(OfficeFixtures.section(width: 11_900, height: 16_800, margin: 9000))
        XCTAssertEqual(noRoom.textArea, CGRect(x: 0, y: 0, width: 595, height: 840), "margins that leave no room are left out")
    }

    // MARK: Tables

    func testOnlyATableWhoseStyleHasLinesIsDrawnWithThem() async throws {
        let cell = paragraph("A cell with enough words in it to fill all of its width")
        let body = table(style: "TableGrid", cell: cell) + paragraph("Between") + table(cell: cell)
        let draft = try await prepare("Tables.docx", word(body))
        let page = try XCTUnwrap(pages(draft.pdf).first)
        let between = try Int(place(of: "Between", on: page).minY * 2)
        let pixels = try await Pixels(draft, page: 0, scale: 2)
        let lines = (0..<pixels.height).filter { pixels.longestRun(inRow: $0) > 300 }
        XCTAssertTrue(lines.allSatisfy { $0 <= between }, "the second table has none: \(lines), \(between)")
        let separate = lines.indices.count(where: { $0 == 0 || lines[$0] - lines[$0 - 1] > 4 })
        XCTAssertEqual(separate, 3, "above, between and below the two rows of the first: \(lines)")
    }

    func testTheLinesOfATableComeFromItselfThenItsStyles() throws {
        let cell = paragraph("Cell"), none = Self.borders("nil")
        let nested = table(style: "TableGrid", cell: table(cell: cell) + cell)
        let changed = table("<w:tblPrChange w:id=\"1\" w:author=\"A\"><w:tblPr>\(Self.borders("single"))</w:tblPr></w:tblPrChange>", cell: cell)
        let body = [table(cell: cell), table(style: "MyGrid", cell: cell), table(style: "TableGrid", none, cell: cell),
                    table(Self.borders("double"), cell: cell), changed, nested].joined(separator: paragraph("Between"))
        let parts = try XCTUnwrap(OfficeFile.read(file("Lines.docx", word(body))).word)
        XCTAssertEqual(parts.tablesHaveLines, [false, true, false, true, false, true, false, false, false, false],
                       "a style takes lines from the one it is based on, and a nested table has its own")
    }

    // MARK: Pages

    func testAPageBreakStartsAPage() async throws {
        let inside = "<w:p><w:r><w:t>Second</w:t><w:br w:type=\"page\"/><w:t>Third</w:t></w:r></w:p>"
        let draft = try await prepare("Breaks.docx", word(paragraph("First") + pageBreak + inside + pageBreak + pageBreak + paragraph("Fifth")))
        let pages = try pages(draft.pdf)
        XCTAssertEqual(texts(pages), ["First", "Second", "Third", "", "Fifth"], "two breaks in a row leave a blank page")
        for (index, text) in ["First", "Second", "Third", nil, "Fifth"].enumerated() {
            guard let text else { continue }
            XCTAssertEqual(try place(of: text, on: pages[index]).minY, 72, accuracy: 6, "\(text) is at the top")
        }
    }

    func testEveryLineOfALongFileIsOnOnePageInsideItsMargins() async throws {
        let draft = try await prepare("Long.docx", word((1...200).map { paragraph("Line\($0)") }.joined()))
        let found = try texts(pages(draft.pdf))
        XCTAssertEqual(found.joined(separator: " "), (1...200).map { "Line\($0)" }.joined(separator: " "), "each once, in order")
        XCTAssertEqual(found.count, 4, "about 52 lines fit on a page")
        for page in draft.pageSizes.indices {
            XCTAssertEqual(draft.pageSizes[page].width, 595.3, accuracy: 0.1)
            XCTAssertEqual(draft.pageSizes[page].height, 841.9, accuracy: 0.1)
            let inked = try await Pixels(draft, page: page, scale: 2).inked
            XCTAssertFalse(inked.isNull)
            XCTAssertTrue(CGRect(x: 142, y: 142, width: 907, height: 1400).contains(inked), "page \(page) has ink at \(inked)")
        }
    }

    func testAPictureWiderThanTheTextShrinksToFit() async throws {
        let blue = UIGraphicsImageRenderer(size: CGSize(width: 50, height: 10)).pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 50, height: 10))
        }
        let draft = try await prepare("Wide.docx", word(OfficeFixtures.picture(width: 720, height: 144) + paragraph("Below"), picture: blue))
        let below = try place(of: "Below", on: XCTUnwrap(pages(draft.pdf).first))
        let pixels = try await Pixels(draft, page: 0, scale: 1)
        let rows = (0..<pixels.height).filter { pixels.longestRun(inRow: $0) > 400 }
        XCTAssertEqual(pixels.inked.minX, 72, accuracy: 2)
        XCTAssertEqual(pixels.inked.maxX, 523, accuracy: 2, "as wide as the text")
        XCTAssertEqual(rows.count, 90, accuracy: 2, "in its own proportions")
        XCTAssertEqual(below.minY, CGFloat(72 + rows.count), accuracy: 8, "without a gap after it")
    }

    func testMorePagesThanTheLimitAreTooLarge() async throws {
        var limits = OfficeLimits.standard
        limits.pages = 2
        let two = paragraph("First") + pageBreak + paragraph("Second")
        let draft = try await prepare("Two.docx", word(two), limits: limits)
        XCTAssertEqual(draft.pageCount, 2)
        do {
            _ = try await prepare("Three.docx", word(two + pageBreak + paragraph("Third")), limits: limits)
            XCTFail("the file must be refused")
        } catch {
            XCTAssertEqual(error as? OfficeImportError, .tooLarge, "\(error)")
        }
    }

    // MARK: Dividing

    func testAnyMixOfBoxesIsDividedWithoutCuttingOne() {
        let page: CGFloat = 700
        for seed in 1...300 as ClosedRange<UInt64> {
            var random = SplitMix64(state: seed), boxes: [ClosedRange<CGFloat>] = [], breaks: [CGFloat] = [], end: CGFloat = 0
            for _ in 0..<Int.random(in: 0...120, using: &random) {
                end += CGFloat.random(in: 0...20, using: &random)
                switch Int.random(in: 0..<10, using: &random) {
                case 0:
                    breaks.append(end)
                case 1:
                    // A picture, now and then taller than a page.
                    let height = CGFloat.random(in: 20...1000, using: &random)
                    boxes.append(end...end + height)
                    end += height
                case 2:
                    // A table row with lines in it.
                    let top = end
                    for _ in 0..<Int.random(in: 1...80, using: &random) {
                        boxes.append(end + 1...end + 14)
                        end += 15
                    }
                    boxes.append(top...end)
                default:
                    boxes.append(end...end + 13)
                    end += 13
                }
            }
            let slices = WordPages.slices(height: end, page: page, boxes: boxes.shuffled(using: &random), breaks: breaks)
            XCTAssertEqual(slices.first?.lowerBound, 0)
            XCTAssertEqual(slices.last?.upperBound, end)
            XCTAssertTrue(zip(slices, slices.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound }, "nothing is left out or doubled, seed \(seed)")
            XCTAssertTrue(slices.allSatisfy { $0.upperBound - $0.lowerBound <= page + 0.001 }, "seed \(seed)")
            let cuts = slices.dropFirst().map(\.lowerBound)
            XCTAssertTrue(breaks.allSatisfy(cuts.contains), "a page starts at every break, seed \(seed)")
            for box in boxes where box.upperBound - box.lowerBound <= page {
                XCTAssertFalse(cuts.contains { box.lowerBound < $0 && $0 < box.upperBound }, "\(box) is cut, seed \(seed)")
            }
        }
    }

    func testALongPageIsDividedWhereItShould() {
        func slices(_ height: CGFloat, _ boxes: [ClosedRange<CGFloat>], _ breaks: [CGFloat] = []) -> [Range<CGFloat>] {
            WordPages.slices(height: height, page: 100, boxes: boxes, breaks: breaks)
        }
        XCTAssertEqual(slices(0, []), [0..<0], "an empty file is one blank page")
        XCTAssertEqual(slices(100, [0...100]), [0..<100])
        XCTAssertEqual(slices(150, [0...90, 90...110, 110...150]), [0..<90, 90..<150], "above the line that would cross the foot")
        XCTAssertEqual(slices(250, [0...250]), [0..<100, 100..<200, 200..<250], "a picture taller than a page is cut at its foot")
        XCTAssertEqual(slices(150, [0...150, 0...60, 60...120, 120...150]), [0..<60, 60..<150], "a tall row is cut at its lines")
        XCTAssertEqual(slices(40, [0...20, 20...40], [20, 20]), [0..<20, 20..<20, 20..<40])
        XCTAssertEqual(slices(60, [0...40, 40...60], [30]), [0..<40, 40..<60], "a break beside a picture takes effect below it")
    }

    func testSpaceLeftOverAtTheFootMakesNoPage() {
        XCTAssertEqual(WordPages.pages(height: 108, page: 100, boxes: [0...95], breaks: []), [0..<100])
        XCTAssertEqual(WordPages.pages(height: 210, page: 100, boxes: [0...95, 205...210], breaks: [205]), [0..<100, 205..<210])
        XCTAssertEqual(WordPages.pages(height: 130, page: 100, boxes: [0...95, 110...130], breaks: [105, 110]), [0..<100, 105..<110, 110..<130], "a page between two breaks stays, though it is blank")
    }

    // MARK: Whole files

    func testAFileFromGoogleDocsComesInTheSameWay() async throws {
        let store = try makeStore()
        // Google packs its exports in its own way, names the font itself, and gives each table its lines.
        let styles = """
            <w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Arial" w:cs="Arial" w:eastAsia="Arial" w:hAnsi="Arial"/>\
            <w:sz w:val="22"/><w:szCs w:val="22"/><w:lang w:val="en"/></w:rPr></w:rPrDefault></w:docDefaults>\
            <w:style w:type="paragraph" w:styleId="Normal" w:default="1"><w:name w:val="normal"/></w:style>\
            <w:style w:type="table" w:styleId="TableNormal" w:default="1"><w:name w:val="Table Normal"/></w:style>\
            <w:style w:type="table" w:styleId="Table1"><w:basedOn w:val="TableNormal"/><w:tblPr/></w:style>
            """
        let body = paragraph("Shared agenda") + table(style: "Table1", Self.borders("single"), cell: paragraph("Budget"))
            + pageBreak + paragraph("Photosynthesis") + OfficeFixtures.section(width: 12_240, height: 15_840)
        let export = try OfficeFixtures.word(body: body, styles: styles, packing: .google)
        let draft = try await prepare("Agenda.docx", export)
        XCTAssertEqual(draft.pageSizes, Array(repeating: CGSize(width: 612, height: 792), count: 2))
        XCTAssertEqual(draft.missingWords, [])
        XCTAssertEqual(store.root.packageIDs(), [], "nothing is added before the import")
        let preview = await draft.preview(page: 1, width: 306)
        XCTAssertEqual(preview?.cgImage?.width, 306)
        XCTAssertEqual(preview?.cgImage?.height, 396)

        let id = try await store.importOffice(draft, folder: nil)
        XCTAssertEqual(store.record(id)?.title, "Agenda")
        let package = NotebookPackage(root: store.root, id: id)
        let pages = try await package.readManifest().manifest.pages
        XCTAssertEqual(pages.count, draft.pageCount)
        let original = try XCTUnwrap(pages.last?.original)
        XCTAssertEqual(original.name, "Agenda.docx")
        XCTAssertEqual(try Data(contentsOf: package.assetURL(original.file)), export)
        let words = ["Shared agenda", "Budget", "Photosynthesis"]
        await waitUntil { words.allSatisfy { store.searchText(for: id).contains($0) } }
        for word in words { XCTAssertTrue(store.searchText(for: id).contains(word), word) }
    }

    func testWhatTheSystemCantPlaceIsConvertedOrListedAsMissing() async throws {
        let drawing = "http://schemas.openxmlformats.org/drawingml/2006", shapes = "http://schemas.microsoft.com/office/word/2010/wordprocessingShape"
        let place = "<a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"1828800\" cy=\"914400\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom>"
        let textBox = """
            <w:p><w:r><w:t>Anchor</w:t></w:r><w:r><mc:AlternateContent xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006">\
            <mc:Choice xmlns:wps="\(shapes)" Requires="wps"><w:drawing><wp:anchor xmlns:wp="\(drawing)/wordprocessingDrawing" distT="0" distB="0" distL="0" distR="0" \
            simplePos="0" relativeHeight="1" behindDoc="0" locked="0" layoutInCell="1" allowOverlap="1"><wp:simplePos x="0" y="0"/>\
            <wp:positionH relativeFrom="column"><wp:posOffset>914400</wp:posOffset></wp:positionH>\
            <wp:positionV relativeFrom="paragraph"><wp:posOffset>0</wp:posOffset></wp:positionV><wp:extent cx="1828800" cy="914400"/>\
            <wp:effectExtent l="0" t="0" r="0" b="0"/><wp:wrapSquare wrapText="bothSides"/><wp:docPr id="1" name="Box"/><wp:cNvGraphicFramePr/>\
            <a:graphic xmlns:a="\(drawing)/main"><a:graphicData uri="\(shapes)"><wps:wsp><wps:cNvSpPr txBox="1"/><wps:spPr>\(place)</wps:spPr>\
            <wps:txbx><w:txbxContent>\(paragraph("Boxed"))</w:txbxContent></wps:txbx><wps:bodyPr/></wps:wsp></a:graphicData></a:graphic>\
            </wp:anchor></w:drawing></mc:Choice></mc:AlternateContent></w:r></w:p>
            """
        let noted = "<w:p><w:r><w:t>Noted</w:t></w:r><w:r><w:footnoteReference w:id=\"1\"/></w:r></w:p>"
        let equation = """
            <w:p><m:oMath xmlns:m="http://schemas.openxmlformats.org/officeDocument/2006/math"><m:r><m:t>energy</m:t></m:r></m:oMath></w:p>
            """
        let arabic = "<w:p><w:pPr><w:bidi/></w:pPr><w:r><w:rPr><w:rtl/></w:rPr><w:t>مرحبا بالعالم</w:t></w:r></w:p>"
        let firstSection = "<w:p><w:pPr>\(OfficeFixtures.section())</w:pPr></w:p>"
        let columns = OfficeFixtures.section(width: 16_838, height: 11_906, margin: 720, more: "<w:cols w:num=\"2\" w:space=\"708\"/>")
        let body = paragraph("Opening") + textBox + noted + equation + arabic + firstSection + paragraph("Columns")
        let draft = try await prepare("Unusual.docx", word(body, notes: ["Underneath"], section: columns))

        XCTAssertTrue(draft.pageSizes.allSatisfy { abs($0.width - 595.3) < 0.1 }, "all pages take the size of the first section")
        let shown = try texts(pages(draft.pdf)).joined(separator: " ").precomposedStringWithCompatibilityMapping
        for word in ["Opening", "Anchor", "Boxed", "Noted", "Underneath", "energy", "مرحبا", "بالعالم", "Columns"] {
            XCTAssertTrue(shown.contains(word) || draft.missingWords.contains(word), "\(word) is lost in silence")
        }
        for word in ["Opening", "Anchor", "Noted", "Columns"] { XCTAssertFalse(draft.missingWords.contains(word), word) }
    }
}
