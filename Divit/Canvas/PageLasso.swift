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

// MARK: Changing it

extension PageLasso {
    /// The box round ink and objects, in stack points. Nil for an empty selection.
    static func box(of selection: LassoSelection, turn: CGFloat = 0, pages: [NotebookPage], drawings: [UUID: PKDrawing], frames: [UUID: CGRect]) -> InkBox? {
        let ink = InkLasso.box(of: selection.ink, turn: turn, drawings: drawings, frames: frames)
        let upright = CGAffineTransform(rotationAngle: -turn)
        var corners: [CGPoint] = []
        for page in pages {
            guard let ids = selection.objects[page.id], !ids.isEmpty, let frame = frames[page.id] else { continue }
            let inStack = CGAffineTransform(translationX: frame.minX, y: frame.minY).concatenating(upright)
            for item in page.items where ids.contains(item.id) {
                let toUpright = item.placement.concatenating(inStack), size = item.size
                corners += [CGPoint.zero, CGPoint(x: size.width, y: 0), CGPoint(x: size.width, y: size.height), CGPoint(x: 0, y: size.height)].map { $0.applying(toUpright) }
            }
        }
        guard !corners.isEmpty else { return ink }
        var bounds = ShapeRecognizer.bounds(of: corners)
        if let ink {
            let middle = ink.center.applying(upright)
            bounds = bounds.union(CGRect(x: middle.x - ink.size.width / 2, y: middle.y - ink.size.height / 2, width: ink.size.width, height: ink.size.height))
        }
        return InkBox(center: CGPoint(x: bounds.midX, y: bounds.midY).applying(CGAffineTransform(rotationAngle: turn)), size: bounds.size, turn: turn)
    }

    /// The change held back so that no object passes its own limits; the point it is made about stays still.
    /// Objects can't be stretched one way, so with one in the selection such a change is held back altogether.
    static func allowed(_ change: CGAffineTransform, for selection: LassoSelection, pages: [NotebookPage]) -> CGAffineTransform {
        guard selection.hasObjects else { return change }
        guard change.isEven else { return .identity }
        let factor = change.factor
        var least: CGFloat = 0, most = CGFloat.infinity
        for page in pages {
            guard let ids = selection.objects[page.id], !ids.isEmpty else { continue }
            for item in page.items where ids.contains(item.id) {
                let scales = item.scales(limit: max(page.size.width, page.size.height) * 1.5)
                // An object already past a limit can stay as it is.
                least = max(least, min(scales.lowerBound, 1))
                most = min(most, max(scales.upperBound, 1))
            }
        }
        let held = min(max(factor, least), most)
        guard abs(held - factor) > 1e-9 * factor else { return change }
        // The point p it is made about has p = Lp + t, where L turns and resizes.
        let x = 1 - change.a, y = change.b, length = x * x + y * y
        let still = CGPoint(x: (x * change.tx - y * change.ty) / length, y: (y * change.tx + x * change.ty) / length)
        let turn = change.angle
        let linear = CGAffineTransform(a: held * cos(turn), b: held * sin(turn), c: -held * sin(turn), d: held * cos(turn), tx: 0, ty: 0)
        let moved = still.applying(linear)
        return linear.concatenating(CGAffineTransform(translationX: still.x - moved.x, y: still.y - moved.y))
    }

    /// Changes the selected objects by an even `change` in stack points that `allowed` lets through, or copies them
    /// changed. One whose middle lands on another page goes on top there if that page is in `loaded`, and its middle
    /// always stays on a page. Returns the lists of objects that changed and where the selected ones are now.
    static func changed(_ objects: [UUID: Set<UUID>], by change: CGAffineTransform, copying: Bool = false, pages: [NotebookPage],
                        loaded: Set<UUID>, frames: [UUID: CGRect]) -> (items: [UUID: [PageItem]], objects: [UUID: Set<UUID>]) {
        let sizes = Dictionary(pages.map { ($0.id, $0.size) }, uniquingKeysWith: { first, _ in first })
        var lists: [UUID: [PageItem]] = [:], arrivals: [UUID: [PageItem]] = [:], groups: [UUID: UUID] = [:]
        var result: [UUID: Set<UUID>] = [:]
        for page in pages {
            guard let ids = objects[page.id], !ids.isEmpty, let frame = frames[page.id] else { continue }
            var kept: [PageItem] = []
            for item in page.items {
                guard ids.contains(item.id) else { kept.append(item); continue }
                let middle = CGPoint(x: frame.minX + item.center.x, y: frame.minY + item.center.y).applying(change)
                var target = InkLasso.page(at: middle, frames: frames) ?? page.id
                if !loaded.contains(target) || sizes[target] == nil { target = page.id }
                let origin = frames[target] ?? frame, size = sizes[target] ?? page.size
                var part = item.reshaped(by: change)
                part.center = CGPoint(x: min(max(middle.x - origin.minX, 0), size.width), y: min(max(middle.y - origin.minY, 0), size.height))
                if copying {
                    kept.append(item)
                    part = part.copied(groups: &groups)
                }
                if copying || target != page.id { arrivals[target, default: []].append(part) } else { kept.append(part) }
                result[target, default: []].insert(part.id)
            }
            lists[page.id] = kept
        }
        for page in pages {
            guard let arriving = arrivals[page.id] else { continue }
            lists[page.id] = (lists[page.id] ?? page.items) + arriving
        }
        return (lists, result)
    }
}

extension PageItem {
    /// As large and as far turned as an even change leaves it, about its own middle.
    fileprivate func reshaped(by change: CGAffineTransform) -> PageItem {
        // Turning leaves a factor a hair off 1, which must not lay text out again.
        var copy = abs(change.factor - 1) > 1e-9 ? grown(by: change.factor) : self
        if abs(change.angle) > 1e-9 { copy.rotation = remainder(rotation + change.angle, 2 * .pi) }
        return copy
    }

    /// An object of its own. `groups` has the new group of each group copied so far.
    func copied(groups: inout [UUID: UUID]) -> PageItem {
        var copy = self
        copy.id = UUID()
        copy.raw["agenda"] = nil
        if let group {
            let new = groups[group] ?? UUID()
            groups[group] = new
            copy.group = new
        }
        return copy
    }
}

extension CGAffineTransform {
    /// How many times larger an even change makes things.
    var factor: CGFloat { max(a * d - b * c, 0).squareRoot() }
    /// How far an even change turns things.
    var angle: CGFloat { atan2(b, a) }
    /// Whether nothing is turned, resized or stretched.
    var isMove: Bool { [a - 1, b, c, d - 1].allSatisfy { abs($0) <= 1e-9 } }
}
