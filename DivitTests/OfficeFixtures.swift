import Foundation

/// Word and PowerPoint files made in code, with only the parts a reader needs.
enum OfficeFixtures {
    enum Packing {
        /// As Word and PowerPoint write a part: its sizes, then its data.
        case usual
        /// As Google Docs and Google Slides do: no sizes in front, and the real ones after the data.
        case google
    }

    /// Where the list of types gives the main part's.
    enum Typing {
        /// For the part itself, as Office does.
        case byName
        /// For every part with its extension, as programs made with Microsoft's Open XML SDK can do.
        case byExtension
    }

    struct Slide {
        var text: String
        var isHidden = false
    }

    // MARK: Files

    /// A Word file with one paragraph for each text.
    static func word(_ paragraphs: [String], packing: Packing = .usual) throws -> Data {
        try word(body: paragraphs.map { "<w:p><w:r><w:t>\($0)</w:t></w:r></w:p>" }.joined(), packing: packing)
    }

    static func word(body: String, packing: Packing = .usual) throws -> Data {
        try zip(wordParts(body: body), packing: packing)
    }

    static func wordParts(body: String, typing: Typing = .byName) -> [(name: String, data: Data)] {
        basicParts(main: "word/document.xml", type: "wordprocessingml.document", typing: typing, contents: """
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>\(body)</w:body></w:document>
            """)
    }

    /// The slides' parts are numbered from last to first, as nothing promises that their names follow their order.
    static func powerPoint(_ slides: [Slide], packing: Packing = .usual, typing: Typing = .byName) throws -> Data {
        let numbers = slides.indices.map { slides.count - $0 }
        let list = numbers.map { "<p:sldId id=\"\(255 + $0)\" r:id=\"rId\($0)\"/>" }.joined()
        var parts = basicParts(main: "ppt/presentation.xml", type: "presentationml.presentation", typing: typing, contents: """
            <p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" \
            xmlns:r="\(relationships)"><p:sldIdLst>\(list)</p:sldIdLst></p:presentation>
            """)
        let slideRelations = numbers.map { (id: "rId\($0)", type: "slide", target: "slides/slide\($0).xml") }
        parts.append((name: "ppt/_rels/presentation.xml.rels", data: relations(slideRelations)))
        for (slide, number) in Swift.zip(slides, numbers) {
            parts.append((name: "ppt/slides/slide\(number).xml", data: xml("""
                <p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" \
                xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"\(slide.isHidden ? " show=\"0\"" : "")>\
                <p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>\(slide.text)</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>
                """)))
        }
        return try zip(parts, packing: packing)
    }

    static func excel() throws -> Data {
        try zip(basicParts(main: "xl/workbook.xml", type: "spreadsheetml.sheet", contents: """
            <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheets/></workbook>
            """))
    }

    // MARK: Parts

    private static let relationships = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

    private static func xml(_ contents: String) -> Data {
        Data("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n\(contents)".utf8)
    }

    private static func basicParts(main: String, type: String, typing: Typing = .byName, contents: String) -> [(name: String, data: Data)] {
        let mainType = "application/vnd.openxmlformats-officedocument.\(type).main+xml"
        let types = switch typing {
        case .byName: "<Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/\(main)\" ContentType=\"\(mainType)\"/>"
        case .byExtension: "<Default Extension=\"xml\" ContentType=\"\(mainType)\"/>"
        }
        return [(name: "[Content_Types].xml", data: xml("""
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
            <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\(types)</Types>
            """)),
         (name: "_rels/.rels", data: relations([(id: "rId1", type: "officeDocument", target: main)])),
         (name: main, data: xml(contents))]
    }

    private static func relations(_ all: [(id: String, type: String, target: String)]) -> Data {
        let list = all.map { "<Relationship Id=\"\($0.id)\" Type=\"\(relationships)/\($0.type)\" Target=\"\($0.target)\"/>" }.joined()
        return xml("<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">\(list)</Relationships>")
    }

    // MARK: ZIP

    /// `claims` are sizes to write for a part in place of its real one.
    static func zip(_ parts: [(name: String, data: Data)], packing: Packing = .usual, claims: [String: Int] = [:]) throws -> Data {
        var file = Data(), list = Data()
        for part in parts {
            let name = Data(part.name.utf8)
            let packed = try (part.data as NSData).compressed(using: .zlib) as Data
            let offset = file.count
            let isGoogles = packing == .google
            // The version needed, then the flags, the method (deflate) and an empty date.
            let start = joined(little(20, 2), little(isGoogles ? 8 : 0, 2), little(8, 2), little(0, 4))
            let sizes = joined(little(checksum(part.data), 4), little(packed.count, 4), little(claims[part.name] ?? part.data.count, 4))
            let lengths = joined(little(name.count, 2), little(0, 2))

            file.append(joined(little(0x0403_4B50, 4), start, isGoogles ? Data(count: 12) : sizes, lengths, name, packed))
            if isGoogles { file.append(joined(little(0x0807_4B50, 4), sizes)) }
            list.append(joined(little(0x0201_4B50, 4), little(20, 2), start, sizes, lengths, Data(count: 10), little(offset, 4), name))
        }
        let count = little(parts.count, 2)
        let end = joined(little(0x0605_4B50, 4), Data(count: 4), count, count, little(list.count, 4), little(file.count, 4), little(0, 2))
        return joined(file, list, end)
    }

    private static func joined(_ pieces: Data...) -> Data {
        pieces.reduce(into: Data()) { $0.append($1) }
    }

    private static func checksum(_ data: Data) -> Int {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 }
        }
        return Int(~crc)
    }

    private static func little(_ number: Int, _ bytes: Int) -> Data {
        Data((0..<bytes).map { UInt8(truncatingIfNeeded: number >> ($0 * 8)) })
    }

    // MARK: Older Office files

    /// What Word and PowerPoint write for a file with a password.
    static func passwordProtected() -> Data {
        container(streams: ["Version", "DataSpaceMap", "Primary", "EncryptionInfo", "EncryptedPackage"])
    }

    /// A .doc file from before 2007.
    static func oldWord() -> Data { container(streams: ["1Table", "WordDocument"]) }

    /// An OLE container: a header, one table sector, then the directory with four entries to a sector.
    private static func container(streams: [String]) -> Data {
        let free = 0xFFFF_FFFF, endOfChain = 0xFFFF_FFFE, tableSector = 0xFFFF_FFFD
        let entries = [(name: "Root Entry", type: 5)] + streams.map { (name: $0, type: 2) }
        let sectors = (entries.count + 3) / 4

        var file = Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
        file.append(joined(Data(count: 16), little(0x3E, 2), little(3, 2), little(0xFFFE, 2), little(9, 2), little(6, 2), Data(count: 10)))
        // One table sector, then the directory from sector 1, and no small streams or further tables.
        let header = [1, 1, 0, 4096, endOfChain, 0, endOfChain, 0]
        let tables = [0] + Array(repeating: free, count: 108)
        let directory = (1...sectors).map { $0 == sectors ? endOfChain : $0 + 1 }
        let unused = Array(repeating: free, count: 127 - sectors)
        for number in [header, tables, [tableSector], directory, unused].joined() { file.append(little(number, 4)) }

        for entry in entries {
            let name = Data(entry.name.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
            let none = little(free, 4)
            file.append(joined(name, Data(count: 64 - name.count), little(name.count + 2, 2), little(entry.type, 1), little(1, 1)))
            file.append(joined(none, none, none, Data(count: 48)))
        }
        file.append(Data(count: (sectors * 4 - entries.count) * 128))
        return file
    }
}
