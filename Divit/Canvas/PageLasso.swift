import PencilKit

/// What a person can choose for the lasso to pick up.
enum LassoKind: CaseIterable, Sendable {
    case handwriting, highlighter, shape, picture, text
}

extension Set where Element == LassoKind {
    static var all: Set<LassoKind> { Set(LassoKind.allCases) }
    static var ink: Set<LassoKind> { [.handwriting, .highlighter, .shape] }
}

/// What the lasso holds across pages: ink and objects together.
struct LassoSelection: Equatable, Sendable {
    /// Stroke places by page.
    var ink: InkSelection
    /// Object IDs by page.
    var objects: [UUID: Set<UUID>]

    init(ink: InkSelection = [:], objects: [UUID: Set<UUID>] = [:]) {
        self.ink = ink
        self.objects = objects
    }

    var hasObjects: Bool { objects.values.contains { !$0.isEmpty } }
    var isEmpty: Bool { !hasObjects && ink.values.allSatisfy(\.isEmpty) }
}

/// The one place that decides what a lasso can catch.
enum PageLasso {
    /// How much of a stroke's length or an object's area has to be inside the loop.
    static let leastShare = 0.6
    /// An object's area is measured along this many lines across it.
    private static let lines = 200

    /// `outline` and `frames` are in stack points. Pages with nothing caught are left out of the result.
    static func caught(inside outline: [CGPoint], pages: [NotebookPage], drawings: [UUID: PKDrawing], frames: [UUID: CGRect],
                       picking kinds: Set<LassoKind> = .all) -> LassoSelection {
        var result = LassoSelection()
        guard outline.count >= 3 else { return result }
        let box = ShapeRecognizer.bounds(of: outline)
        for page in pages {
            guard let frame = frames[page.id], frame.intersects(box) else { continue }
            let local = outline.map { CGPoint(x: $0.x - frame.minX, y: $0.y - frame.minY) }
            if let drawing = drawings[page.id] {
                let picked = strokes(in: drawing, inside: local, picking: kinds)
                if !picked.isEmpty { result.ink[page.id] = picked }
            }
            // Reading a page's objects takes time, so a lasso for ink alone doesn't.
            if !kinds.isSubset(of: Set<LassoKind>.ink) {
                let objects = page.items.filter { canCatch($0, picking: kinds) && isMostly($0, inside: local) }
                if !objects.isEmpty { result.objects[page.id] = Set(objects.map(\.id)) }
            }
        }
        return result
    }

    private static func strokes(in drawing: PKDrawing, inside polygon: [CGPoint], picking kinds: Set<LassoKind>) -> [Int] {
        guard !kinds.isDisjoint(with: Set<LassoKind>.ink) else { return [] }
        let inside = InkLasso.strokes(in: drawing, inside: polygon)
        guard !inside.isEmpty, !kinds.isSuperset(of: Set<LassoKind>.ink) else { return inside }
        let strokes = drawing.strokes
        return inside.filter { kinds.contains(kind(of: strokes[$0])) }
    }

    private static func canCatch(_ item: PageItem, picking kinds: Set<LassoKind>) -> Bool {
        guard !item.isLocked, let kind = kind(of: item) else { return false }
        return kinds.contains(kind)
    }

    /// Highlighter ink is always highlighter, even when it draws a shape.
    private static func kind(of stroke: PKStroke) -> LassoKind {
        if stroke.ink.inkType == .marker { return .highlighter }
        return ShapeGeometry.shape(of: stroke) == nil ? .handwriting : .shape
    }

    /// Nil for an object this version doesn't draw, which nobody can see to catch.
    private static func kind(of item: PageItem) -> LassoKind? {
        switch item.content {
        case .image, .tape, .voice: .picture
        case .sticker: item.sticker == nil ? nil : .picture
        case .text, .link: .text
        case .unknown: nil
        }
    }

    /// Whether enough of an object's area, as it stands turned, is inside an outline in its page's points.
    private static func isMostly(_ item: PageItem, inside polygon: [CGPoint]) -> Bool {
        guard item.size.width > 0, item.size.height > 0, item.boundingBox.intersects(ShapeRecognizer.bounds(of: polygon)) else { return false }
        // In these points the object is upright, one wide and `lines` high, with a line through the middle of each step down.
        let count = CGFloat(lines)
        let upright = item.placement.inverted().concatenating(CGAffineTransform(scaleX: 1 / item.size.width, y: count / item.size.height))
            .concatenating(CGAffineTransform(translationX: 0, y: -0.5))
        let outline = polygon.map { $0.applying(upright) }
        var crossings = [[CGFloat]](repeating: [], count: lines)
        var from = outline[outline.count - 1]
        for to in outline {
            let first = max(min(from.y, to.y).rounded(.up), 0), end = min(max(from.y, to.y).rounded(.up), count)
            if first < end {
                for line in Int(first)..<Int(end) {
                    let x = from.x + (to.x - from.x) * (CGFloat(line) - from.y) / (to.y - from.y)
                    crossings[line].append(min(max(x, 0), 1))
                }
            }
            from = to
        }
        // Along a line, the outline is entered at one crossing and left at the next.
        let inside = crossings.reduce(CGFloat(0)) { total, line in
            let sorted = line.sorted()
            return stride(from: 1, to: sorted.count, by: 2).reduce(total) { $0 + sorted[$1] - sorted[$1 - 1] }
        }
        // Half a line is as near as this measures.
        return inside + 0.5 >= CGFloat(leastShare) * count
    }
}
