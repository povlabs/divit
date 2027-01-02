import CoreGraphics
import Foundation

/// What a Word file says about its pages, its text and its tables that the system leaves out when it converts one.
struct WordParts: Sendable {
    /// The paper of the first section, in points.
    let pageSize: CGSize
    /// What its margins leave, measured from the top left corner.
    let textArea: CGRect
    /// For text with no size or font of its own.
    let fontSize: Double
    let fontName: String
    /// For each table of the body, in the order they start, whether it is drawn with lines.
    let tablesHaveLines: [Bool]

    /// A file may have no styles and no theme.
    init(document: Data, styles: Data?, theme: Data?) throws {
        let styles = try styles.map(WordStyles.init) ?? WordStyles()
        fontSize = styles.fontSize
        fontName = try styles.font.name(in: theme)

        var paper: [String: String] = [:], margins: [String: String] = [:], sections = 0, tables: [WordTable] = []
        try WordXML.read(document) { path, attributes in
            if path.last == "sectPr" { sections += 1 }
            if sections == 1, path.ends(with: ["sectPr", "pgSz"]) { paper = attributes }
            if sections == 1, path.ends(with: ["sectPr", "pgMar"]) { margins = attributes }
            // A table's own properties come before its rows, so before any table inside it.
            if path.last == "tbl" { tables.append(WordTable()) }
            if path.contains("tbl") { tables[tables.count - 1].read(path, attributes, in: "tbl") }
        }
        let size = Self.size(of: paper)
        pageSize = size
        textArea = Self.textArea(of: size, margins: margins)
        tablesHaveLines = tables.map(styles.hasLines)
    }

    /// The file gives lengths in twentieths of a point.
    private static func points(_ length: String?) -> Double? { length.flatMap(Double.init).map { $0 / 20 } }

    /// Word allows paper of up to 22 inches. Without a size it is Letter.
    private static func size(of paper: [String: String]) -> CGSize {
        let allowed = 72.0...1584.0
        guard let width = points(paper["w"]), let height = points(paper["h"]), allowed.contains(width), allowed.contains(height) else {
            return CGSize(width: 612, height: 792)
        }
        return CGSize(width: width, height: height)
    }

    private static func textArea(of size: CGSize, margins: [String: String]) -> CGRect {
        // One below zero is a margin that a tall header doesn't push down.
        func margin(_ name: String) -> Double { abs(points(margins[name]) ?? 72) }
        let left = margin("left") + abs(points(margins["gutter"]) ?? 0), top = margin("top")
        let area = CGRect(x: left, y: top, width: Double(size.width) - left - margin("right"), height: Double(size.height) - top - margin("bottom"))
        // Margins that leave no room for a few words can't be meant. Only `size` tells when they leave less than nothing.
        return area.size.width >= 36 && area.size.height >= 36 ? area : CGRect(origin: .zero, size: size)
    }
}

/// The style and the lines of one table, or of a style for tables. Lines are by side, and false where there is to be none.
private struct WordTable {
    var style: String?
    var lines: [String: Bool] = [:]

    /// Takes what belongs to the whole table, not to a row or to a part such as the first column.
    mutating func read(_ path: [String], _ attributes: [String: String], in owner: String) {
        if path.ends(with: [owner, "tblPr", "tblStyle"]) { style = attributes["val"] }
        if path.dropLast().ends(with: [owner, "tblPr", "tblBorders"]), let side = path.last {
            lines[side] = !["none", "nil"].contains(attributes["val"] ?? "none")
        }
    }
}

/// The parts of word/styles.xml that are needed.
private struct WordStyles {
    /// Word's own, for a file that gives none.
    private(set) var fontSize = 10.0
    private(set) var font = WordFont.named("Times New Roman")
    /// The styles for tables. The style of one of them is the one it is based on.
    private var tables: [String: WordTable] = [:]
    /// The style of a table that names none.
    private var defaultTable: String?

    init() {}

    init(_ xml: Data) throws {
        var size: Double?, font: WordFont?, tables: [String: WordTable] = [:], current: String?, defaultTable: String?
        try WordXML.read(xml) { path, attributes in
            if path.ends(with: ["rPrDefault", "rPr", "sz"]) {
                // In half points.
                size = attributes["val"].flatMap(Double.init).map { $0 / 2 }
            } else if path.ends(with: ["rPrDefault", "rPr", "rFonts"]) {
                font = WordFont(attributes)
            } else if path.last == "style" {
                current = attributes["type"] == "table" ? attributes["styleId"] : nil
                guard let current else { return }
                tables[current] = WordTable()
                if ["1", "true", "on"].contains(attributes["default"]) { defaultTable = current }
            } else if let current, path.contains("style") {
                if path.ends(with: ["style", "basedOn"]) { tables[current]?.style = attributes["val"] }
                tables[current]?.read(path, attributes, in: "style")
            }
        }
        if let size, (1...1638).contains(size) { fontSize = size }
        if let font { self.font = font }
        self.tables = tables
        self.defaultTable = defaultTable
    }

    /// A table's own lines come before those of its style, and a style's before those of the one it is based on.
    func hasLines(_ table: WordTable) -> Bool {
        var lines = table.lines, next = table.style ?? defaultTable, seen: Set<String> = []
        while let name = next, seen.insert(name).inserted, let style = tables[name] {
            lines.merge(style.lines) { own, _ in own }
            next = style.style
        }
        return lines.values.contains(true)
    }
}

/// A font by its name, or by its part in the theme.
private enum WordFont {
    case named(String)
    case headings, text

    init?(_ attributes: [String: String]) {
        if let part = attributes["asciiTheme"] ?? attributes["hAnsiTheme"] {
            self = part.hasPrefix("major") ? .headings : .text
        } else if let name = attributes["ascii"] ?? attributes["hAnsi"], !name.isEmpty {
            self = .named(name)
        } else {
            return nil
        }
    }

    func name(in theme: Data?) throws -> String {
        let part: String
        switch self {
        case .named(let name): return name
        case .headings: part = "majorFont"
        case .text: part = "minorFont"
        }
        var found: String?
        if let theme {
            try WordXML.read(theme) { path, attributes in
                if path.ends(with: [part, "latin"]) { found = attributes["typeface"] }
            }
        }
        return found.flatMap { $0.isEmpty ? nil : $0 } ?? "Times New Roman"
    }
}

private enum WordXML {
    /// Calls `visit` at the start of each element, with the names of those it is in and its own last. Names have no prefix.
    /// Leaves out tracked deletions, what something was before a tracked change, and second copies kept for older apps.
    static func read(_ xml: Data, visit: @escaping (_ path: [String], _ attributes: [String: String]) -> Void) throws {
        var path: [String] = [], skipped = 0
        try OfficeXML.read(xml, start: { name, attributes in
            if skipped > 0 || ["del", "moveFrom", "Fallback"].contains(name) || name.hasSuffix("PrChange") {
                skipped += 1
                return
            }
            path.append(name)
            let plain = attributes.map { ($0.key.split(separator: ":").last.map(String.init) ?? $0.key, $0.value) }
            visit(path, Dictionary(plain, uniquingKeysWith: { first, _ in first }))
        }, end: { _ in
            if skipped > 0 { skipped -= 1 } else { path.removeLast() }
        })
    }
}

private extension BidirectionalCollection where Element == String {
    func ends(with names: [String]) -> Bool { suffix(names.count).elementsEqual(names) }
}
