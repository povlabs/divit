import Foundation
import PencilKit

/// A page to start new pages from: its paper, its size and, where the person chose to keep it, its ink. Nothing else on
/// the page comes along. It is one JSON file with no paths in it, so a file from someone else can't name a place to write.
struct PageTemplate: Sendable, Identifiable {
    static let currentVersion = 1

    enum Paper: Sendable, Equatable {
        case pattern(PaperTemplate, PaperColor)
        /// A one-page PDF or a picture, carried whole.
        case file(Data, ext: String)
    }

    enum Failure: LocalizedError, Equatable {
        case damaged, newer, missing, whiteboard, unsupportedPage

        var errorDescription: String? {
            switch self {
            case .damaged: String(localized: "This template couldn't be read. It may be damaged.")
            case .newer: String(localized: "This template was made by a newer version of Divit. Update the app, then try again.")
            case .missing: String(localized: "This template couldn't be found. It may have been deleted.")
            case .whiteboard: String(localized: "A whiteboard can't be saved as a template.")
            case .unsupportedPage: String(localized: "This page can't be saved as a template.")
            }
        }
    }

    let id: UUID
    var name: String
    var paper: Paper
    var size: CGSize
    var ink: PKDrawing?

    init(id: UUID = UUID(), name: String, paper: Paper, size: CGSize, ink: PKDrawing? = nil) {
        self.id = id
        self.name = name
        self.paper = paper
        self.size = size
        self.ink = ink
    }

    /// Up to the longest side a PDF page can have, which a whiteboard is well past.
    static func isPageSize(_ size: CGSize) -> Bool {
        let sides: ClosedRange<CGFloat> = 1...14_400
        return sides.contains(size.width) && sides.contains(size.height)
    }
}

extension PageTemplate {
    /// A file to send leaves out the ID, which only means something on this iPad.
    func encoded(keepingID: Bool = true) throws -> Data {
        var object: [String: JSONValue] = [
            "version": .number(Double(Self.currentVersion)),
            "name": .string(name),
            "paper": paper.json,
            "width": .number(Double(size.width)),
            "height": .number(Double(size.height)),
        ]
        if keepingID { object["id"] = .string(id.uuidString) }
        if let ink, !ink.strokes.isEmpty { object["ink"] = .string(ink.dataRepresentation().base64EncodedString()) }
        return try JSONValue.object(object).serialized()
    }

    /// Checks everything before it returns. The version comes first, so a newer file is never called damaged.
    static func decode(_ data: Data) throws -> PageTemplate {
        guard let object = (try? JSONValue.parse(data))?.objectValue, let version = object["version"]?.doubleValue, version >= 1 else {
            throw Failure.damaged
        }
        guard version <= Double(currentVersion) else { throw Failure.newer }
        guard let name = object["name"]?.stringValue, let width = object["width"]?.doubleValue, let height = object["height"]?.doubleValue,
              case let size = CGSize(width: width, height: height), isPageSize(size) else { throw Failure.damaged }
        var id = UUID()
        if let raw = object["id"] {
            guard let kept = raw.uuidValue else { throw Failure.damaged }
            id = kept
        }
        return PageTemplate(id: id, name: name, paper: try Paper(json: object["paper"]), size: size, ink: try ink(from: object["ink"]))
    }

    private static func ink(from json: JSONValue?) throws -> PKDrawing? {
        guard let json else { return nil }
        guard let data = json.stringValue.flatMap({ Data(base64Encoded: $0) }), let drawing = try? NotebookPackage.decodeInk(data) else {
            throw Failure.damaged
        }
        return drawing.strokes.isEmpty ? nil : drawing
    }
}

extension PageTemplate.Paper {
    fileprivate var json: JSONValue {
        switch self {
        case .pattern(let pattern, let color): .object(["pattern": .string(pattern.rawValue), "color": .string(color.rawValue)])
        case .file(let data, let ext): .object(["data": .string(data.base64EncodedString()), "ext": .string(ext)])
        }
    }

    /// A pattern or colour this version doesn't know is a newer version's. It never turns into blank white paper.
    fileprivate init(json: JSONValue?) throws {
        if let pattern = json?["pattern"]?.stringValue, let color = json?["color"]?.stringValue {
            guard let pattern = PaperTemplate(rawValue: pattern), let color = PaperColor(rawValue: color) else { throw PageTemplate.Failure.newer }
            self = .pattern(pattern, color)
        } else if let data = json?["data"]?.stringValue.flatMap({ Data(base64Encoded: $0) }), let ext = json?["ext"]?.stringValue,
                  case let paper = Self.file(data, ext: ext), paper.opens {
            self = paper
        } else {
            throw PageTemplate.Failure.damaged
        }
    }

    /// Whether there is a page to draw in it.
    var opens: Bool {
        switch self {
        case .pattern: true
        case .file(let data, let ext): PaperShelf.size(of: data, ext: ext) != nil
        }
    }
}
