import Foundation
import CoreGraphics

/// Why a Word or PowerPoint file can't come in. Each message names the way that always works: a PDF.
enum OfficeImportError: LocalizedError, Equatable, CaseIterable {
    case unsupported, damaged, passwordProtected, tooLarge, notConverted

    var errorDescription: String? {
        switch self {
        case .unsupported: String(localized: "This isn't a Word (.docx) or PowerPoint (.pptx) file. Export it as a PDF from Word or PowerPoint, or from the app it was made in, then import the PDF.")
        case .damaged: String(localized: "This file couldn't be read. It may be damaged or not fully downloaded yet. If it opens in Word or PowerPoint, export it as a PDF there, then import the PDF.")
        case .passwordProtected: String(localized: "This file is password protected. Remove the password in Word or PowerPoint, or export it as a PDF there, then import it again.")
        case .tooLarge: String(localized: "This file is too large to import. Export it as a PDF from Word or PowerPoint, then import the PDF.")
        case .notConverted: String(localized: "This file couldn't be turned into pages. Export it as a PDF from Word or PowerPoint, then import the PDF.")
        }
    }
}

enum OfficeKind: Sendable, Equatable { case word, powerPoint }

/// How large a file may be before it is refused, so that converting it doesn't use up the iPad's memory.
struct OfficeLimits: Sendable {
    var fileBytes: Int
    var unpackedBytes: Int
    var pages: Int

    static let standard = OfficeLimits(fileBytes: 200_000_000, unpackedBytes: 1_000_000_000, pages: 500)
}

/// A Word or PowerPoint file that has been checked, and what it says about itself. What kind it is comes from its contents,
/// not its name or its maker, so an export from Google Docs or Google Slides is read the same way.
struct OfficeFile: Sendable {
    let kind: OfficeKind
    /// The words of the Word body and its notes, or of the slides that are not hidden.
    let text: String
    /// How many slides are not hidden. Nil for a Word file.
    let shownSlides: Int?
    /// In points. Nil for a Word file, and when the file gives no size that PowerPoint allows.
    let slideSize: CGSize?
    /// What the system leaves out of a Word file. Nil for a PowerPoint file.
    let word: WordParts?

    static func read(_ url: URL, limits: OfficeLimits = .standard) throws -> OfficeFile {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= limits.fileBytes else { throw OfficeImportError.tooLarge }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if let container = OLEContainer(data) {
            throw container.hasStream(named: "EncryptedPackage") ? OfficeImportError.passwordProtected : .unsupported
        }
        let package = OfficePackage(archive: try ZipArchive(data), limit: limits.unpackedBytes)
        let (kind, main) = try package.mainPart()
        let contents = try package.part(main)
        // Before any words are read: that takes memory of its own, and a slide can be listed many times.
        try package.archive.checkUnpackedSize(limit: limits.unpackedBytes)
        switch kind {
        case .word:
            // The system shows no notes, so their words are only here to be noticed as missing.
            let notes = try ["footnotes", "endnotes"].compactMap { try package.part(ofType: $0, namedBy: main) }
            let text = try ([contents] + notes).map { try OfficeText($0).text }.filter { !$0.isEmpty }.joined(separator: "\n")
            let word = try WordParts(document: contents, styles: package.part(ofType: "styles", namedBy: main),
                                     theme: package.part(ofType: "theme", namedBy: main))
            return OfficeFile(kind: kind, text: text, shownSlides: nil, slideSize: nil, word: word)
        case .powerPoint:
            let shown = try package.slides(of: main, contents).map { try OfficeText(package.part($0)) }.filter { !$0.isHidden }
            return OfficeFile(kind: kind, text: shown.map(\.text).joined(separator: "\n"), shownSlides: shown.count,
                              slideSize: try package.slideSize(contents), word: nil)
        }
    }
}

// MARK: The package

/// The parts of a Word or PowerPoint file and how they name each other.
private struct OfficePackage {
    let archive: ZipArchive
    let limit: Int

    private static let mainTypes: [String: OfficeKind] = [
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml": .word,
        "application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml": .powerPoint
    ]

    /// A part that another one names, so the file is damaged without it.
    func part(_ name: String) throws -> Data {
        guard let part = try archive.part(name, limit: limit) else { throw OfficeImportError.damaged }
        return part
    }

    /// The first part of a type that another one names, such as a document's styles. Nil when there is none.
    func part(ofType type: String, namedBy part: String) throws -> Data? {
        guard try archive.part(Self.relationshipsName(of: part), limit: limit) != nil,
              let target = try relationships(of: part).first(where: { $0.type.hasSuffix("/\(type)") })?.target else { return nil }
        return try archive.part(target, limit: limit)
    }

    /// The part the file starts from, and its kind. A whole ZIP file without one is another kind of file, as is one whose
    /// main part is of another type, such as an Excel file's.
    func mainPart() throws -> (OfficeKind, String) {
        guard let types = try archive.part("[Content_Types].xml", limit: limit) else { throw OfficeImportError.unsupported }
        guard let main = try relationships(of: "").first(where: { $0.type.hasSuffix("/officeDocument") })?.target,
              let kind = try Self.mainTypes[Self.contentType(of: main, in: types)] else { throw OfficeImportError.unsupported }
        return (kind, main)
    }

    /// The slides in the order they are shown, hidden ones too.
    func slides(of main: String, _ contents: Data) throws -> [String] {
        var ids: [String] = []
        try OfficeXML.read(contents, start: { name, attributes in
            // A slide has an `id` of its own beside the `r:id` that names its part.
            guard name == "sldId", let id = attributes.first(where: { $0.key.hasSuffix(":id") })?.value else { return }
            ids.append(id)
        })
        let targets = Dictionary(try relationships(of: main).map { ($0.id, $0.target) }, uniquingKeysWith: { first, _ in first })
        return try ids.map { id in
            guard let target = targets[id] else { throw OfficeImportError.damaged }
            return target
        }
    }

    /// The file gives it in units of 1/12,700 of a point. PowerPoint allows 1 to 56 inches.
    func slideSize(_ contents: Data) throws -> CGSize? {
        let allowed = 914_400.0...51_206_400.0
        var size: CGSize?
        try OfficeXML.read(contents, start: { name, attributes in
            guard name == "sldSz", let width = attributes["cx"].flatMap(Double.init), let height = attributes["cy"].flatMap(Double.init),
                  allowed.contains(width), allowed.contains(height) else { return }
            size = CGSize(width: width / 12_700, height: height / 12_700)
        })
        return size
    }

    /// A part has the type given for its own name, or else the one for its extension. Either way is valid for the main
    /// part: Office names it, and programs made with Microsoft's Open XML SDK can use the extension.
    private static func contentType(of part: String, in types: Data) throws -> String {
        let fileExtension = part.split(separator: ".").last.map { $0.lowercased() }
        var own: String?, shared: String?
        try OfficeXML.read(types, start: { name, attributes in
            guard let type = attributes["ContentType"]?.lowercased() else { return }
            if name == "Override", let named = attributes["PartName"], Self.path(named, from: "").lowercased() == part.lowercased() {
                own = type
            } else if name == "Default", attributes["Extension"]?.lowercased() == fileExtension {
                shared = type
            }
        })
        return own ?? shared ?? ""
    }

    private struct Relationship {
        let id: String
        let type: String
        let target: String
    }

    /// The parts that one part names. The file as a whole, with no name, names its main part.
    private func relationships(of part: String) throws -> [Relationship] {
        let folder = Self.folder(of: part)
        var all: [Relationship] = []
        try OfficeXML.read(self.part(Self.relationshipsName(of: part)), start: { name, attributes in
            guard name == "Relationship", let id = attributes["Id"], let type = attributes["Type"], let target = attributes["Target"] else { return }
            all.append(Relationship(id: id, type: type, target: Self.path(target, from: folder)))
        })
        return all
    }

    private static func folder(of part: String) -> String {
        part.split(separator: "/").dropLast().map { $0 + "/" }.joined()
    }

    private static func relationshipsName(of part: String) -> String {
        let folder = Self.folder(of: part)
        return "\(folder)_rels/\(part.dropFirst(folder.count)).rels"
    }

    /// The name of a part in the archive. One that starts with a slash counts from the top, any other from `folder`.
    private static func path(_ target: String, from folder: String) -> String {
        var steps: [Substring] = target.hasPrefix("/") ? [] : folder.split(separator: "/")
        for step in target.split(separator: "/") where step != "." {
            if step == ".." { _ = steps.popLast() } else { steps.append(step) }
        }
        return steps.joined(separator: "/")
    }
}

// MARK: Words

/// The words of a Word body, of its notes or of one slide, a line for each paragraph.
private struct OfficeText {
    let text: String
    let isHidden: Bool

    /// Tracked deletions, where moved text came from, and the second copy of a shape kept for older apps.
    private static let leftOut: Set<String> = ["del", "moveFrom", "Fallback"]

    init(_ xml: Data) throws {
        var lines: [String] = []
        // A text box sits inside the paragraph it is anchored to, which goes on after it.
        var paragraphs: [String] = []
        var skipped = 0, isText = false, isHidden = false
        func add(_ text: String) {
            guard let last = paragraphs.indices.last else { return }
            paragraphs[last] += text
        }
        try OfficeXML.read(xml, start: { name, attributes in
            if skipped > 0 || Self.leftOut.contains(name) {
                skipped += 1
                return
            }
            switch name {
            case "sld": isHidden = ["0", "false"].contains(attributes["show"])
            case "p": paragraphs.append("")
            case "t": isText = true
            case "br", "cr": add("\n")
            case "tab", "ptab": add(" ")
            case "noBreakHyphen": add("-")
            default: break
            }
        }, end: { name in
            if skipped > 0 {
                skipped -= 1
                return
            }
            switch name {
            case "p": if let line = paragraphs.popLast() { lines.append(line) }
            case "t": isText = false
            default: break
            }
        }, text: { if isText, skipped == 0 { add($0) } })
        text = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
        self.isHidden = isHidden
    }
}

/// Reads XML from start to end, with the names of elements without their prefix. XML that breaks off is a damaged file.
final class OfficeXML: NSObject, XMLParserDelegate {
    private let start: (String, [String: String]) -> Void
    private let end: (String) -> Void
    private let text: (String) -> Void

    private init(start: @escaping (String, [String: String]) -> Void, end: @escaping (String) -> Void, text: @escaping (String) -> Void) {
        self.start = start
        self.end = end
        self.text = text
    }

    static func read(_ xml: Data, start: @escaping (String, [String: String]) -> Void, end: @escaping (String) -> Void = { _ in },
                     text: @escaping (String) -> Void = { _ in }) throws {
        let reader = OfficeXML(start: start, end: end, text: text)
        let parser = XMLParser(data: xml)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        // The parser doesn't keep its delegate alive.
        guard withExtendedLifetime(reader, { parser.parse() }) else { throw OfficeImportError.damaged }
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        start(name, attributes)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        end(name)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text(string)
    }
}

// MARK: Older Office files

/// The container of Office files from before 2007. Word and PowerPoint still put a file with a password into one.
private struct OLEContainer {
    private static let magic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]

    private let data: Data

    /// Nil when the data is not such a container.
    init?(_ data: Data) {
        guard data.starts(with: Self.magic) else { return nil }
        self.data = data
    }

    /// Follows the directory from sector to sector. False when it can't be read.
    func hasStream(named name: String) -> Bool {
        guard let shift = data.number(at: 30, bytes: 2), shift == 9 || shift == 12 else { return false }
        let sectorSize = 1 << shift, numbersPerSector = sectorSize / 4, sectorCount = data.count / sectorSize
        func start(of sector: Int) -> Int { (sector + 1) * sectorSize }

        // The sectors that hold the table of which sector follows which: the first 109 in the header, the rest in a chain.
        var tables = (0..<109).compactMap { data.number(at: 76 + $0 * 4, bytes: 4) }
        var more = data.number(at: 68, bytes: 4)
        while tables.count * numbersPerSector < sectorCount, let sector = more,
              data.slice(at: start(of: sector), count: sectorSize) != nil {
            tables += (0..<numbersPerSector - 1).compactMap { data.number(at: start(of: sector) + $0 * 4, bytes: 4) }
            more = data.number(at: start(of: sector) + sectorSize - 4, bytes: 4)
        }

        let wanted = Data(name.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        var next = data.number(at: 48, bytes: 4)
        // A chain that loops ends with the count.
        for _ in 0..<sectorCount {
            guard let sector = next, let directory = data.slice(at: start(of: sector), count: sectorSize) else { return false }
            for entry in stride(from: 0, to: sectorSize, by: 128) {
                // Type 2 is a stream. The length of the name counts the zero at its end.
                if directory.number(at: entry + 66, bytes: 1) == 2, directory.number(at: entry + 64, bytes: 2) == wanted.count + 2,
                   directory.slice(at: entry, count: wanted.count) == wanted { return true }
            }
            guard tables.indices.contains(sector / numbersPerSector) else { return false }
            next = data.number(at: start(of: tables[sector / numbersPerSector]) + sector % numbersPerSector * 4, bytes: 4)
        }
        return false
    }
}
