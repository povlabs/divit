import XCTest
@testable import Divit

/// A Word or PowerPoint file is checked before anything is done with it, and one that can't come in says why.
final class OfficeFileTests: XCTestCase {
    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = temporaryRoot(self).url.appending(path: name)
        try data.write(to: url)
        return url
    }

    private func assertRefused(_ url: URL, limits: OfficeLimits = .standard, as expected: OfficeImportError,
                               _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try OfficeFile.read(url, limits: limits), message, file: file, line: line) {
            XCTAssertEqual($0 as? OfficeImportError, expected, message, file: file, line: line)
        }
    }

    // MARK: Reading

    func testAWordFileGivesItsWordsAParagraphToALine() throws {
        let read = try OfficeFile.read(file("Handout.docx", OfficeFixtures.word(["First line", "Second line"])))
        XCTAssertEqual(read.kind, .word)
        XCTAssertEqual(read.text, "First line\nSecond line")
        XCTAssertNil(read.shownSlides)
    }

    func testAPresentationLeavesOutItsHiddenSlidesAndKeepsTheOrder() throws {
        let slides = [OfficeFixtures.Slide(text: "Opening"), .init(text: "Secret", isHidden: true), .init(text: "Closing")]
        let read = try OfficeFile.read(file("Talk.pptx", OfficeFixtures.powerPoint(slides)))
        XCTAssertEqual(read.kind, .powerPoint)
        XCTAssertEqual(read.text, "Opening\nClosing")
        XCTAssertEqual(read.shownSlides, 2)
    }

    func testDeletedAndMovedWordsAreLeftOutAndATextBoxCountsOnce() throws {
        let body = """
            <w:p><w:r><w:t>Hel</w:t></w:r><w:r><w:t>lo</w:t></w:r>\
            <w:del><w:r><w:delText> gone</w:delText></w:r></w:del>\
            <w:moveFrom><w:r><w:t> moved</w:t></w:r></w:moveFrom>\
            <w:ins><w:r><w:tab/><w:t>there</w:t></w:r></w:ins></w:p>\
            <w:p><w:r><w:t>Be</w:t></w:r><w:r><mc:AlternateContent xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006">\
            <mc:Choice Requires="wps"><w:txbxContent><w:p><w:r><w:t>Box</w:t></w:r></w:p></w:txbxContent></mc:Choice>\
            <mc:Fallback><w:txbxContent><w:p><w:r><w:t>Box</w:t></w:r></w:p></w:txbxContent></mc:Fallback>\
            </mc:AlternateContent></w:r><w:r><w:t>side</w:t></w:r></w:p>
            """
        XCTAssertEqual(try OfficeFile.read(file("Changes.docx", OfficeFixtures.word(body: body))).text, "Hello there\nBox\nBeside")
    }

    func testAFilePackedAsGooglesExportsAreReadsTheSame() throws {
        let paragraphs = ["Shared from Google Docs", "Grüße, 你好"]
        let slides = [OfficeFixtures.Slide(text: "One"), .init(text: "Two", isHidden: true), .init(text: "Three")]
        for (usual, google) in [(try OfficeFixtures.word(paragraphs), try OfficeFixtures.word(paragraphs, packing: .google)),
                                (try OfficeFixtures.powerPoint(slides), try OfficeFixtures.powerPoint(slides, packing: .google))] {
            XCTAssertNotEqual(usual, google)
            let expected = try OfficeFile.read(file("Usual", usual)), read = try OfficeFile.read(file("Google", google))
            XCTAssertFalse(read.text.isEmpty)
            XCTAssertEqual(read.kind, expected.kind)
            XCTAssertEqual(read.text, expected.text)
            XCTAssertEqual(read.shownSlides, expected.shownSlides)
        }
    }

    func testAMainPartWhoseTypeIsGivenForItsExtensionIsRead() throws {
        let word = try OfficeFixtures.zip(OfficeFixtures.wordParts(body: "<w:p><w:r><w:t>Report</w:t></w:r></w:p>", typing: .byExtension))
        let document = try OfficeFile.read(file("Report.docx", word))
        XCTAssertEqual(document.kind, .word)
        XCTAssertEqual(document.text, "Report")

        let talk = try OfficeFile.read(file("Talk.pptx", OfficeFixtures.powerPoint([.init(text: "Opening"), .init(text: "Closing")], typing: .byExtension)))
        XCTAssertEqual(talk.kind, .powerPoint)
        XCTAssertEqual(talk.text, "Opening\nClosing")
        XCTAssertEqual(talk.shownSlides, 2)
    }

    // MARK: Refusing

    func testAFileCutShortOrOfPlainTextIsDamaged() throws {
        for (name, whole) in [("Cut.docx", try OfficeFixtures.word(["Some words"])), ("Cut.pptx", try OfficeFixtures.powerPoint([.init(text: "Some words")]))] {
            XCTAssertNoThrow(try OfficeFile.read(file(name, whole)))
            for length in [0, 3, whole.count / 2, whole.count - 1] {
                assertRefused(try file(name, whole.prefix(length)), as: .damaged, "\(name) cut to \(length) bytes")
            }
            assertRefused(try file(name, Data("only some plain text, not a document".utf8)), as: .damaged)
        }
    }

    func testAFileWithABrokenOrMissingPartIsDamaged() throws {
        assertRefused(try file("Broken.docx", OfficeFixtures.word(body: "<w:p><w:r>")), as: .damaged)
        let parts = OfficeFixtures.wordParts(body: "")
        assertRefused(try file("Missing.docx", OfficeFixtures.zip(parts.filter { $0.name != "word/document.xml" })), as: .damaged)
    }

    func testAFileWithAPasswordIsRefusedAsPasswordProtected() throws {
        for name in ["Private.docx", "Private.pptx"] {
            assertRefused(try file(name, OfficeFixtures.passwordProtected()), as: .passwordProtected)
        }
    }

    func testAnExcelFileAndAnOldWordFileAreUnsupported() throws {
        assertRefused(try file("Budget.xlsx", OfficeFixtures.excel()), as: .unsupported)
        assertRefused(try file("Budget.docx", OfficeFixtures.excel()), as: .unsupported, "the name doesn't decide")
        assertRefused(try file("Letter.doc", OfficeFixtures.oldWord()), as: .unsupported)
    }

    func testAFileOverTheSizeLimitIsTooLarge() throws {
        let url = try file("Huge.pptx", Data())
        let handle = try FileHandle(forWritingTo: url)
        // Grown without writing, so it takes no room on the disk.
        try handle.truncate(atOffset: UInt64(OfficeLimits.standard.fileBytes))
        assertRefused(url, as: .damaged, "a file of exactly the limit is looked into")
        try handle.truncate(atOffset: UInt64(OfficeLimits.standard.fileBytes) + 1)
        try handle.close()
        assertRefused(URL(filePath: url.path(percentEncoded: false)), as: .tooLarge)
    }

    func testASmallFileThatSwellsIsTooLargeWhateverItClaims() throws {
        let picture = "word/media/image1.png"
        let parts = OfficeFixtures.wordParts(body: "") + [(name: picture, data: Data(count: 500_000))]
        var limits = OfficeLimits.standard
        limits.unpackedBytes = 100_000
        for claims: [String: Int] in [[:], [picture: 10]] {
            let url = try file("Swells.docx", OfficeFixtures.zip(parts, claims: claims))
            XCTAssertLessThan(try Data(contentsOf: url).count, 10_000)
            assertRefused(url, limits: limits, as: .tooLarge)
        }
        XCTAssertNoThrow(try OfficeFile.read(file("Fits.docx", OfficeFixtures.zip(parts))))
    }

    func testManyPartsThatSwellTogetherAreTooLarge() throws {
        let pictures = (1...5).map { (name: "word/media/image\($0).png", data: Data(count: 30_000)) }
        var limits = OfficeLimits.standard
        limits.unpackedBytes = 100_000
        assertRefused(try file("Many.docx", OfficeFixtures.zip(OfficeFixtures.wordParts(body: "") + pictures)), limits: limits, as: .tooLarge)
    }

    // MARK: Messages

    func testEachMessageSuggestsAPDFInEveryLanguage() throws {
        let messages = try OfficeImportError.allCases.map { try XCTUnwrap($0.errorDescription) }
        XCTAssertEqual(Set(messages).count, messages.count, "each says something else")
        for code in ["en", "de", "es", "fr", "zh-Hans", "zh-Hant"] {
            let language = try XCTUnwrap(Bundle.main.path(forResource: code, ofType: "lproj").flatMap(Bundle.init(path:)), "\(code) is built in")
            for message in messages {
                let text = language.localizedString(forKey: message, value: nil, table: nil)
                if code != "en" { XCTAssertNotEqual(text, message, "\(code) has its own words") }
                for name in ["PDF", "Word", "PowerPoint"] { XCTAssertTrue(text.contains(name), "\(name) in \(code): \(text)") }
            }
        }
    }
}
