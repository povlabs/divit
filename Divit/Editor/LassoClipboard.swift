import PencilKit

/// Ink and objects in stack points, with the files the objects need.
struct LassoClipping: Sendable {
    var ink: PKDrawing
    var items: [PageItem]
    /// Contents by the names the objects know them by. The names are never used as paths.
    var files: [String: Data]
}

extension LassoClipping {
    /// The names of the files the objects can't be shown or played without.
    var neededFiles: Set<String> { Set(items.flatMap(\.files)) }

    /// Whether it holds something, every file is there, and this version draws every object.
    var isWhole: Bool {
        !(ink.strokes.isEmpty && items.isEmpty) && items.allSatisfy { $0.content != .unknown } && neededFiles.allSatisfy { files[$0] != nil }
    }

    /// The upright box round all of it. Null when it is empty.
    var bounds: CGRect { items.reduce(ink.strokes.isEmpty ? .null : ink.bounds) { $0.union($1.boundingBox) } }
}

/// What the lasso copied. Ink alone is on the clipboard as `InkClipboard` puts it; with objects it is one item that only Divit reads.
@MainActor
enum LassoClipboard {
    static let type = "com.povlabs.divit.lasso"

    private struct Stored: Codable {
        var ink: Data
        /// JSON, as the manifest lists a page's objects.
        var items: Data
        var files: [String: Data]
    }

    /// False, with the clipboard as it was, when the clipping can't be written down.
    static func copy(_ clipping: LassoClipping) -> Bool {
        guard !clipping.items.isEmpty else {
            InkClipboard.copy(clipping.ink)
            return true
        }
        guard let items = try? JSONValue.array(clipping.items.map(\.json)).serialized(pretty: false) else { return false }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(Stored(ink: clipping.ink.dataRepresentation(), items: items, files: clipping.files)) else { return false }
        InkClipboard.pasteboard.setItems([[type: data]])
        return true
    }

    /// Uses InkClipboard.pasteboard, so tests swap one pasteboard. Nil when it holds no mixed copy, or one that can't be read.
    static func clipping() -> LassoClipping? {
        guard let data = InkClipboard.pasteboard.data(forPasteboardType: type),
              let stored = try? PropertyListDecoder().decode(Stored.self, from: data),
              let ink = try? NotebookPackage.decodeInk(stored.ink),
              let entries = try? JSONValue.parse(stored.items).arrayValue else { return nil }
        let clipping = LassoClipping(ink: ink, items: entries.compactMap(PageItem.init(json:)), files: stored.files)
        return clipping.items.count == entries.count && clipping.isWhole ? clipping : nil
    }
}

extension PageItem {
    /// The same object with its file under the name `names` has for it.
    func renamingFile(_ names: [String: String]) -> PageItem {
        var copy = self
        switch content {
        case .image(let file):
            if let name = names[file] { copy.content = .image(file: name) }
        case .voice(var note):
            if let name = names[note.file] {
                note.file = name
                copy.content = .voice(note)
            }
        case .sticker, .text, .link, .tape, .unknown: break
        }
        return copy
    }
}

extension NotebookPackage {
    /// The contents of files in `assets/`, by name. Nil when any of them isn't there or can't be read.
    @concurrent
    nonisolated func assetContents(_ names: Set<String>) async -> [String: Data]? {
        guard !names.isEmpty else { return [:] }
        let there = Dictionary(storedAssets().map { ($0.lastPathComponent, $0) }, uniquingKeysWith: { first, _ in first })
        var contents: [String: Data] = [:]
        for name in names {
            guard let url = there[name], let data = try? Data(contentsOf: url) else { return nil }
            contents[name] = data
        }
        return contents
    }

    /// Puts files from another place in `assets/`, and returns the name each has here by the name it came with. One
    /// the notebook already has is used again, and any other gets a new name.
    func takeAssets(_ files: [String: Data]) throws -> [String: String] {
        let there = files.isEmpty ? [] : storedAssets()
        var names: [String: String] = [:]
        for (name, data) in files {
            let ending = (name as NSString).pathExtension
            let ext = !ending.isEmpty && ending.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? ending : "data"
            let same = there.first { url in
                url.pathExtension == ext && (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize == data.count && (try? Data(contentsOf: url)) == data
            }
            names[name] = try same?.lastPathComponent ?? writeAsset(data, ext: ext)
        }
        return names
    }

    /// Listed from the folder, so a name from anywhere else is only ever compared with these.
    private nonisolated func storedAssets() -> [URL] {
        let files = try? FileManager.default.contentsOfDirectory(at: assetsDirectory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: .skipsHiddenFiles)
        return (files ?? []).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }
    }
}
