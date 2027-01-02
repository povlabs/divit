import Foundation

/// Word and PowerPoint files made in code, with the parts that a reader and the system need.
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
        /// Colours are six hex digits.
        var background = "FFFFFF"
        var color = "000000"
        /// A web address that the slide takes a picture from.
        var linkedPicture: String?
        var notes: String?
    }

    private struct Relation {
        var id: String
        var type: String
        var target: String
        var isExternal = false
    }

    /// A part beside the main one, with its full name in the file.
    private struct Part {
        var name: String
        var type: String
        var contents: String
        var relations: [Relation] = []
    }

    // MARK: Files

    /// A Word file with one paragraph for each text.
    static func word(_ paragraphs: [String], packing: Packing = .usual) throws -> Data {
        try word(body: paragraphs.map { "<w:p><w:r><w:t>\($0)</w:t></w:r></w:p>" }.joined(), packing: packing)
    }

    static func word(body: String, packing: Packing = .usual) throws -> Data {
        try zip(wordParts(body: body), packing: packing)
    }

    /// A Word file with the parts beside its text that Word and Google Docs write too. `styles` go inside `w:styles`,
    /// `notes` are footnotes, numbered from 1, `textFont` is the theme's, and `picture` is a PNG that `picture(width:height:)`
    /// shows.
    static func word(body: String, styles: String, textFont: String? = nil, notes: [String] = [], picture: Data? = nil,
                     packing: Packing = .usual) throws -> Data {
        var others = [Part(name: "word/styles.xml", type: "wordprocessingml.styles", contents: "<w:styles \(wordNames)>\(styles)</w:styles>")]
        var relations = [Relation(id: "rIdStyles", type: "styles", target: "styles.xml")]
        if let textFont {
            others.append(theme(1, name: "word/theme/theme1.xml", textFont: textFont))
            relations.append(Relation(id: "rIdTheme", type: "theme", target: "theme/theme1.xml"))
        }
        if !notes.isEmpty {
            let list = Swift.zip(1..., notes).map { "<w:footnote w:id=\"\($0)\"><w:p><w:r><w:t>\($1)</w:t></w:r></w:p></w:footnote>" }.joined()
            others.append(Part(name: "word/footnotes.xml", type: "wordprocessingml.footnotes", contents: "<w:footnotes \(wordNames)>\(list)</w:footnotes>"))
            relations.append(Relation(id: "rIdNotes", type: "footnotes", target: "footnotes.xml"))
        }
        var parts = basicParts(main: "word/document.xml", type: "wordprocessingml.document", contents: """
            <w:document \(wordNames)><w:body>\(body)</w:body></w:document>
            """, others: others)
        if let picture {
            parts.append((name: "word/media/image1.png", data: picture))
            relations.append(Relation(id: "rIdPicture", type: "image", target: "media/image1.png"))
        }
        parts.append((name: "word/_rels/document.xml.rels", data: Self.relations(relations)))
        return try zip(parts, packing: packing)
    }

    /// A paragraph with the file's picture, its size in points.
    static func picture(width: Int, height: Int) -> String {
        let extent = "cx=\"\(width * 12_700)\" cy=\"\(height * 12_700)\"", drawing = "http://schemas.openxmlformats.org/drawingml/2006"
        return """
            <w:p><w:r><w:drawing><wp:inline xmlns:wp="\(drawing)/wordprocessingDrawing"><wp:extent \(extent)/><wp:docPr id="1" name="Picture"/>\
            <a:graphic xmlns:a="\(drawing)/main"><a:graphicData uri="\(drawing)/picture"><pic:pic xmlns:pic="\(drawing)/picture">\
            <pic:nvPicPr><pic:cNvPr id="1" name="Picture"/><pic:cNvPicPr/></pic:nvPicPr>\
            <pic:blipFill><a:blip r:embed="rIdPicture"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>\
            <pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext \(extent)/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr>\
            </pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>
            """
    }

    /// The paper and margins of a section, in twentieths of a point, with the same margin on all sides.
    static func section(width: Int = 11_906, height: Int = 16_838, margin: Int = 1440, more: String = "") -> String {
        """
        <w:sectPr><w:pgSz w:w="\(width)" w:h="\(height)"/><w:pgMar w:top="\(margin)" w:right="\(margin)" w:bottom="\(margin)" \
        w:left="\(margin)" w:header="708" w:footer="708" w:gutter="0"/>\(more)</w:sectPr>
        """
    }

    static func wordParts(body: String, typing: Typing = .byName) -> [(name: String, data: Data)] {
        basicParts(main: "word/document.xml", type: "wordprocessingml.document", typing: typing, contents: """
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>\(body)</w:body></w:document>
            """)
    }

    /// The slides' parts are numbered from last to first, as nothing promises that their names follow their order.
    /// `size` is in units of 1/12,700 of a point. PowerPoint always lists the master of the notes, and the system refuses
    /// a file with notes that doesn't.
    static func powerPoint(_ slides: [Slide], packing: Packing = .usual, typing: Typing = .byName,
                           size: (width: Int, height: Int) = (12_192_000, 6_858_000), listsNotesMaster: Bool = true) throws -> Data {
        let hasNotes = slides.contains { $0.notes != nil }, listsNotes = hasNotes && listsNotesMaster
        let numbers = slides.indices.map { slides.count - $0 }
        let list = numbers.map { "<p:sldId id=\"\(255 + $0)\" r:id=\"rId\($0)\"/>" }.joined()
        let notesList = listsNotes ? "<p:notesMasterIdLst><p:notesMasterId r:id=\"rIdNotes\"/></p:notesMasterIdLst>" : ""
        let contents = """
            <p:presentation \(slideNames)>\
            <p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rIdMaster"/></p:sldMasterIdLst>\(notesList)\
            <p:sldIdLst>\(list)</p:sldIdLst><p:sldSz cx="\(size.width)" cy="\(size.height)"/><p:notesSz cx="6858000" cy="9144000"/></p:presentation>
            """
        var relations = numbers.map { Relation(id: "rId\($0)", type: "slide", target: "slides/slide\($0).xml") }
        relations.append(Relation(id: "rIdMaster", type: "slideMaster", target: "slideMasters/slideMaster1.xml"))
        relations.append(Relation(id: "rIdTheme", type: "theme", target: "theme/theme1.xml"))
        if listsNotes { relations.append(Relation(id: "rIdNotes", type: "notesMaster", target: "notesMasters/notesMaster1.xml")) }

        var others = [theme(1), slideMaster, slideLayout]
        if hasNotes { others += [theme(2), notesMaster] }
        for (slide, number) in Swift.zip(slides, numbers) {
            others.append(part(for: slide, number: number, size: size))
            if let notes = slide.notes { others.append(notesPart(notes, number: number)) }
        }
        var parts = basicParts(main: "ppt/presentation.xml", type: "presentationml.presentation", typing: typing, contents: contents, others: others)
        parts.append((name: "ppt/_rels/presentation.xml.rels", data: Self.relations(relations)))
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

    private static func basicParts(main: String, type: String, typing: Typing = .byName, contents: String,
                                   others: [Part] = []) -> [(name: String, data: Data)] {
        let office = "application/vnd.openxmlformats-officedocument"
        let mainType = "\(office).\(type).main+xml"
        let types = switch typing {
        case .byName: "<Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/\(main)\" ContentType=\"\(mainType)\"/>"
        case .byExtension: "<Default Extension=\"xml\" ContentType=\"\(mainType)\"/>"
        }
        let otherTypes = others.map { "<Override PartName=\"/\($0.name)\" ContentType=\"\(office).\($0.type)+xml\"/>" }.joined()
        var parts: [(name: String, data: Data)] = [
            (name: "[Content_Types].xml", data: xml("""
                <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
                <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
                <Default Extension="png" ContentType="image/png"/>\(types)\(otherTypes)</Types>
                """)),
            (name: "_rels/.rels", data: relations([Relation(id: "rId1", type: "officeDocument", target: main)])),
            (name: main, data: xml(contents))
        ]
        for part in others {
            parts.append((name: part.name, data: xml(part.contents)))
            guard !part.relations.isEmpty, let slash = part.name.lastIndex(of: "/") else { continue }
            let file = part.name[part.name.index(after: slash)...]
            parts.append((name: "\(part.name[..<slash])/_rels/\(file).rels", data: relations(part.relations)))
        }
        return parts
    }

    private static func relations(_ all: [Relation]) -> Data {
        let list = all.map { relation in
            let mode = relation.isExternal ? " TargetMode=\"External\"" : ""
            return "<Relationship Id=\"\(relation.id)\" Type=\"\(relationships)/\(relation.type)\" Target=\"\(relation.target)\"\(mode)/>"
        }.joined()
        return xml("<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">\(list)</Relationships>")
    }

    private static let wordNames = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" xmlns:r=\"\(relationships)\""

    // MARK: Parts of a presentation

    private static let slideNames = """
        xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" \
        xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="\(relationships)"
        """

    private static let colorMap = """
        <p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" \
        accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/>
        """

    private static func fill(_ color: String) -> String { "<a:solidFill><a:srgbClr val=\"\(color)\"/></a:solidFill>" }

    private static func background(_ color: String) -> String {
        "<p:bg><p:bgPr>\(fill(color))<a:effectLst/></p:bgPr></p:bg>"
    }

    private static func shapes(_ contents: String) -> String {
        """
        <p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr><a:xfrm>\
        <a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>\(contents)</p:spTree>
        """
    }

    private static func place(x: Int, y: Int, width: Int, height: Int) -> String {
        """
        <a:xfrm><a:off x="\(x)" y="\(y)"/><a:ext cx="\(width)" cy="\(height)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom>
        """
    }

    private static func part(for slide: Slide, number: Int, size: (width: Int, height: Int)) -> Part {
        let box = place(x: size.width / 10, y: size.height / 10, width: size.width * 8 / 10, height: size.height / 2)
        var contents = """
            <p:sp><p:nvSpPr><p:cNvPr id="2" name="Text"/><p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr><p:spPr>\(box)<a:noFill/></p:spPr>\
            <p:txBody><a:bodyPr wrap="square"/><a:lstStyle/><a:p><a:r><a:rPr lang="en-US" sz="4400">\(fill(slide.color))\
            <a:latin typeface="Calibri"/></a:rPr><a:t>\(slide.text)</a:t></a:r></a:p></p:txBody></p:sp>
            """
        var relations = [Relation(id: "rId1", type: "slideLayout", target: "../slideLayouts/slideLayout1.xml")]
        if let address = slide.linkedPicture {
            let corner = place(x: 0, y: size.height * 7 / 10, width: size.width / 5, height: size.height / 5)
            contents += """
                <p:pic><p:nvPicPr><p:cNvPr id="3" name="Picture"/><p:cNvPicPr/><p:nvPr/></p:nvPicPr>\
                <p:blipFill><a:blip r:link="rId2"/><a:stretch><a:fillRect/></a:stretch></p:blipFill><p:spPr>\(corner)</p:spPr></p:pic>
                """
            relations.append(Relation(id: "rId2", type: "image", target: address, isExternal: true))
        }
        if slide.notes != nil {
            relations.append(Relation(id: "rId3", type: "notesSlide", target: "../notesSlides/notesSlide\(number).xml"))
        }
        return Part(name: "ppt/slides/slide\(number).xml", type: "presentationml.slide", contents: """
            <p:sld \(slideNames)\(slide.isHidden ? " show=\"0\"" : "")><p:cSld>\(background(slide.background))\(shapes(contents))</p:cSld>\
            <p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>
            """, relations: relations)
    }

    private static func notesPart(_ notes: String, number: Int) -> Part {
        let box = """
            <p:sp><p:nvSpPr><p:cNvPr id="2" name="Notes"/><p:cNvSpPr/><p:nvPr><p:ph type="body" idx="1"/></p:nvPr></p:nvSpPr><p:spPr/>\
            <p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang="en-US"/><a:t>\(notes)</a:t></a:r></a:p></p:txBody></p:sp>
            """
        return Part(name: "ppt/notesSlides/notesSlide\(number).xml", type: "presentationml.notesSlide", contents: """
            <p:notes \(slideNames)><p:cSld>\(shapes(box))</p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:notes>
            """, relations: [Relation(id: "rId1", type: "notesMaster", target: "../notesMasters/notesMaster1.xml"),
                             Relation(id: "rId2", type: "slide", target: "../slides/slide\(number).xml")])
    }

    private static let slideMaster = Part(name: "ppt/slideMasters/slideMaster1.xml", type: "presentationml.slideMaster", contents: """
        <p:sldMaster \(slideNames)><p:cSld>\(background("FFFFFF"))\(shapes(""))</p:cSld>\(colorMap)\
        <p:sldLayoutIdLst><p:sldLayoutId id="2147483649" r:id="rId1"/></p:sldLayoutIdLst>\
        <p:txStyles><p:titleStyle/><p:bodyStyle/><p:otherStyle/></p:txStyles></p:sldMaster>
        """, relations: [Relation(id: "rId1", type: "slideLayout", target: "../slideLayouts/slideLayout1.xml"),
                         Relation(id: "rId2", type: "theme", target: "../theme/theme1.xml")])

    private static let slideLayout = Part(name: "ppt/slideLayouts/slideLayout1.xml", type: "presentationml.slideLayout", contents: """
        <p:sldLayout \(slideNames) type="blank"><p:cSld name="Blank">\(shapes(""))</p:cSld>\
        <p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sldLayout>
        """, relations: [Relation(id: "rId1", type: "slideMaster", target: "../slideMasters/slideMaster1.xml")])

    private static let notesMaster = Part(name: "ppt/notesMasters/notesMaster1.xml", type: "presentationml.notesMaster", contents: """
        <p:notesMaster \(slideNames)><p:cSld>\(background("FFFFFF"))\(shapes(""))</p:cSld>\(colorMap)</p:notesMaster>
        """, relations: [Relation(id: "rId1", type: "theme", target: "../theme/theme2.xml")])

    private static func theme(_ number: Int, name: String? = nil, textFont: String = "Calibri") -> Part {
        let colors = ["dk1": "000000", "lt1": "FFFFFF", "dk2": "44546A", "lt2": "E7E6E6", "accent1": "4472C4", "accent2": "ED7D31",
                      "accent3": "A5A5A5", "accent4": "FFC000", "accent5": "5B9BD5", "accent6": "70AD47", "hlink": "0563C1", "folHlink": "954F72"]
        // The order is part of the format.
        let order = ["dk1", "lt1", "dk2", "lt2", "accent1", "accent2", "accent3", "accent4", "accent5", "accent6", "hlink", "folHlink"]
        let scheme = order.map { "<a:\($0)><a:srgbClr val=\"\(colors[$0] ?? "000000")\"/></a:\($0)>" }.joined()
        let font = "<a:latin typeface=\"\(textFont)\"/><a:ea typeface=\"\"/><a:cs typeface=\"\"/>"
        let fills = String(repeating: "<a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill>", count: 3)
        let line = "<a:ln w=\"6350\"><a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill></a:ln>"
        let effects = String(repeating: "<a:effectStyle><a:effectLst/></a:effectStyle>", count: 3)
        return Part(name: name ?? "ppt/theme/theme\(number).xml", type: "theme", contents: """
            <a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="Office"><a:themeElements>\
            <a:clrScheme name="Office">\(scheme)</a:clrScheme>\
            <a:fontScheme name="Office"><a:majorFont>\(font)</a:majorFont><a:minorFont>\(font)</a:minorFont></a:fontScheme>\
            <a:fmtScheme name="Office"><a:fillStyleLst>\(fills)</a:fillStyleLst><a:lnStyleLst>\(line)\(line)\(line)</a:lnStyleLst>\
            <a:effectStyleLst>\(effects)</a:effectStyleLst><a:bgFillStyleLst>\(fills)</a:bgFillStyleLst></a:fmtScheme>\
            </a:themeElements></a:theme>
            """)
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
