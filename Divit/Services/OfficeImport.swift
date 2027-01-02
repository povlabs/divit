import UIKit
import PDFKit

/// Reads a Word or PowerPoint file and turns it into pages to look at, before anything is added to the library.
enum OfficeImport {
    /// Checks and converts a copy of the file. What this makes lies in a temporary folder of its own, which goes again
    /// when this fails or is cancelled, and otherwise with the draft.
    @MainActor static func prepare(_ url: URL, limits: OfficeLimits = .standard) async throws -> OfficeDraft {
        try await ExportFolder.make(.office) { @MainActor folder in
            let original = folder.appending(path: "original", directoryHint: .isDirectory).appending(path: url.lastPathComponent)
            let file = try await inBackground {
                try copy(url, to: original)
                return try OfficeFile.read(original, limits: limits)
            }
            let pdf = folder.appending(path: "pages.pdf")
            // The system goes by the extension, which the file's own name may not have.
            let source = folder.appending(path: file.word == nil ? "source.pptx" : "source.docx")
            try await inBackground { try FileManager.default.copyItem(at: original, to: source) }
            if let word = file.word {
                try await OfficeRenderer.convertDocument(source, parts: word, pageLimit: limits.pages, to: pdf)
            } else {
                let count = file.shownSlides ?? 0
                guard count <= limits.pages else { throw OfficeImportError.tooLarge }
                try await OfficeRenderer.convertSlides(of: source, count: count, size: file.slideSize, to: pdf)
            }
            try? FileManager.default.removeItem(at: source)
            return try await inBackground {
                guard let pages = PDFDocument(url: pdf) else { throw OfficeImportError.notConverted }
                let sheets = (0..<pages.pageCount).compactMap(pages.page(at:))
                return OfficeDraft(name: url.deletingPathExtension().lastPathComponent,
                                   pageSizes: sheets.compactMap(\.pageRef).map(PageRenderer.displaySize(of:)),
                                   missingWords: OfficeWords.missing(from: file.text, in: sheets.compactMap(\.string).joined(separator: "\n")),
                                   pdf: pdf, original: original, folder: folder)
            }
        }
    }

    private static func inBackground<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        let value = try await Task.detached(priority: .userInitiated, operation: work).value
        try Task.checkCancellation()
        return value
    }

    private static func copy(_ source: URL, to target: URL) throws {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        // File providers may need to download or finish writing the file before it can be copied.
        var coordinationError: NSError?
        var copyError: (any Error)?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { granted in
            do { try FileManager.default.copyItem(at: granted, to: target) } catch { copyError = error }
        }
        if let error = (coordinationError as (any Error)?) ?? copyError { throw error }
    }
}

/// A Word or PowerPoint file turned into pages, which can be looked at and then imported or discarded.
struct OfficeDraft: Sendable {
    /// The file's name without its extension.
    let name: String
    /// In points, one for each page.
    let pageSizes: [CGSize]
    var pageCount: Int { pageSizes.count }
    /// Words of the document that no converted page has.
    let missingWords: [String]
    /// The converted pages and the copy of the original, in the draft's own temporary folder.
    let pdf: URL
    let original: URL
    fileprivate let folder: URL

    /// A picture of a page, `width` pixels wide. Page 0 is the first. Nil when there is no such page.
    @concurrent
    func preview(page: Int, width: CGFloat) async -> UIImage? {
        guard pageSizes.indices.contains(page), width >= 1, let sheet = CGPDFDocument(pdf as CFURL)?.page(at: page + 1) else { return nil }
        let shown = pageSizes[page]
        let size = CGSize(width: width.rounded(), height: max((shown.height * width / shown.width).rounded(), 1))
        return UIGraphicsImageRenderer(size: size, format: UIGraphicsImageRendererFormat(scale: 1, opaque: true)).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            PageRenderer.drawPDFPage(sheet, in: context.cgContext, size: size)
        }
    }

    /// Removes the draft's files.
    func discard() {
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Compares the words of a document with those of the pages made from it, to notice text that was lost.
enum OfficeWords {
    /// The words of `document` that `pages` don't have anywhere, each once, as they are written and in their order.
    static func missing(from document: String, in pages: String) -> [String] {
        let printed = PrintedWords(pieces(of: pages))
        var checked: Set<[String]> = []
        return document.split(whereSeparator: \.isWhitespace).compactMap { written in
            let parts = pieces(of: String(written))
            guard checked.insert(parts).inserted, !parts.allSatisfy(printed.has) else { return nil }
            return written.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        }
    }

    /// The runs of letters and digits, alike for text that differs only in case, in ligatures or in characters that
    /// don't show, such as a soft hyphen. "ß" is "SS" in capitals, so capitals come first.
    private static func pieces(of text: String) -> [String] {
        let even = text.precomposedStringWithCompatibilityMapping.uppercased().lowercased()
        var pieces: [String] = [], piece = String.UnicodeScalarView()
        for scalar in even.unicodeScalars where scalar.properties.generalCategory != .format {
            if CharacterSet.alphanumerics.contains(scalar) {
                piece.append(scalar)
            } else if !piece.isEmpty {
                pieces.append(String(piece))
                piece = String.UnicodeScalarView()
            }
        }
        if !piece.isEmpty { pieces.append(String(piece)) }
        return pieces
    }

    private struct PrintedWords {
        private let words: [String]
        private let places: [String: [Int]]
        private let longest: Int

        init(_ words: [String]) {
            self.words = words
            places = Dictionary(grouping: words.indices) { words[$0] }
            longest = words.map(\.count).max() ?? 0
        }

        /// Whether the word is there, whole or broken over lines: then it is a few printed ones in a row.
        func has(_ word: String) -> Bool {
            if places[word] != nil { return true }
            return (0...min(longest, word.count - 1)).contains { length in
                (places[String(word.prefix(length))] ?? []).contains { isWhole(word, from: $0) }
            }
        }

        private func isWhole(_ word: String, from place: Int) -> Bool {
            var rest = Substring(word)
            for next in words[place...] {
                guard rest.hasPrefix(next) else { return false }
                rest = rest.dropFirst(next.count)
                if rest.isEmpty { return true }
            }
            return false
        }
    }
}
