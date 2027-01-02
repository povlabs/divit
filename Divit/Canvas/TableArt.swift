import UIKit
import PencilKit

/// Draws a table on its page: each cell's words, its ink over them, and the lines between cells. Thread-safe.
enum TableArt {
    /// In the table's own points.
    static let lineWidth: CGFloat = 1

    /// Draws in a y-down context from the top left of `rect`, as large in both directions. What is in a cell is cut at the
    /// cell's border, never squashed to fit. Ink that is missing or damaged is left out.
    static func draw(_ table: PageTable, in ctx: CGContext, rect: CGRect, assets: URL, ink style: InkVectors.Style, onDark: Bool) {
        let scale = table.scale(in: rect.size)
        guard scale > 0 else { return }
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.minY)
        for place in table.places where !place.rect.isEmpty {
            let frame = place.rect.applying(CGAffineTransform(scaleX: scale, y: scale)), own = CGRect(origin: .zero, size: place.rect.size)
            ctx.saveGState()
            ctx.clip(to: frame)
            ctx.translateBy(x: frame.minX, y: frame.minY)
            if !place.cell.text.isEmpty {
                ctx.saveGState()
                ctx.scaleBy(x: scale, y: scale)
                TextBox(string: place.cell.text).draw(in: ctx, rect: own, onDark: onDark)
                ctx.restoreGState()
            }
            if let file = place.cell.ink, case .ink(let drawing) = NotebookPackage.objectInk(file, in: assets) {
                InkVectors.draw(drawing, from: own, in: ctx, size: frame.size, style: style)
            }
            ctx.restoreGState()
        }
        drawLines(of: table, scale: scale, color: TextBox.Tint.ink.color(onDark: onDark).withAlphaComponent(0.5), in: ctx)
        ctx.restoreGState()
    }

    /// The outer lines lie just inside the table's edge, so a picture cut to its size has all of them.
    private static func drawLines(of table: PageTable, scale: CGFloat, color: UIColor, in ctx: CGContext) {
        let size = table.size, half = lineWidth / 2
        func edges(_ lines: [PageTable.Line], within length: CGFloat) -> [CGFloat] {
            var ends: [CGFloat] = [0], end: CGFloat = 0
            for line in lines {
                end += line.length
                ends.append(end)
            }
            return ends.map { max(min($0, length - half), half) * scale }
        }
        for x in edges(table.columns, within: size.width) {
            ctx.addLines(between: [CGPoint(x: x, y: 0), CGPoint(x: x, y: size.height * scale)])
        }
        for y in edges(table.rows, within: size.height) {
            ctx.addLines(between: [CGPoint(x: 0, y: y), CGPoint(x: size.width * scale, y: y)])
        }
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(lineWidth * scale)
        ctx.setLineCap(.butt)
        ctx.strokePath()
    }
}

extension PageTable {
    /// A cell and where it stands now: its row and column counted from 0, and its rectangle in the table's own points.
    struct Place {
        var cell: Cell
        var row: Int
        var column: Int
        var rect: CGRect
    }

    /// The cells that hold something, row by row from the top. A cell whose row or column isn't there is left out.
    var places: [Place] {
        let across = Self.spans(of: columns), down = Self.spans(of: rows)
        return cells.compactMap { cell in
            guard let row = down[cell.row], let column = across[cell.column] else { return nil }
            return Place(cell: cell, row: row.index, column: column.index,
                         rect: CGRect(x: column.start, y: row.start, width: column.length, height: row.length))
        }.sorted { ($0.row, $0.column) < ($1.row, $1.column) }
    }

    private static func spans(of lines: [Line]) -> [UUID: (index: Int, start: CGFloat, length: CGFloat)] {
        var spans: [UUID: (index: Int, start: CGFloat, length: CGFloat)] = [:], start: CGFloat = 0
        for (index, line) in lines.enumerated() {
            if spans[line.id] == nil { spans[line.id] = (index, start, line.length) }
            start += line.length
        }
        return spans
    }

    /// How large the table's own points are in a box of `size`: one scale both ways, so nothing is squashed. 0 when the
    /// table has no width or height.
    func scale(in size: CGSize) -> CGFloat {
        let own = self.size
        guard own.width > 0, own.height > 0 else { return 0 }
        return min(size.width / own.width, size.height / own.height)
    }

    /// The typed words, row by row from the top, each cell's on a line of their own.
    var typedText: String {
        places.map(\.cell.words).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// What VoiceOver says of a cell, rows and columns counted from 1. Nil for a row or column that isn't there.
    func spokenCell(row: UUID, column: UUID) -> String? {
        guard let down = rows.firstIndex(where: { $0.id == row }), let across = columns.firstIndex(where: { $0.id == column }) else { return nil }
        let cell = cell(row: row, column: column), words = cell?.words ?? ""
        switch (words.isEmpty, cell?.ink != nil) {
        case (false, false): return String(localized: "Row \(down + 1), column \(across + 1): \(words)")
        case (true, true): return String(localized: "Row \(down + 1), column \(across + 1): handwriting")
        case (false, true): return String(localized: "Row \(down + 1), column \(across + 1): \(words), handwriting")
        case (true, false): return String(localized: "Row \(down + 1), column \(across + 1): empty")
        }
    }
}

/// A cell's ink on a page: its file in `assets/`, the cell's size in the table's own points, and the way from the cell's
/// top left corner to the page.
struct CellInk: Sendable, Hashable {
    var file: String
    var size: CGSize
    var toPage: CGAffineTransform

    /// What the cell's handwriting is read from: its file, which never changes, and how much of it the cell shows.
    var readingKey: String { "\(file)@\(Double(size.width)),\(Double(size.height))" }

    /// The strokes that show in the cell, put where they lie on the page and cut at the cell's border. None when the file
    /// is missing or damaged.
    func strokes(assets: URL) -> [PKStroke] {
        guard case .ink(let drawing) = NotebookPackage.objectInk(file, in: assets) else { return [] }
        let cell = CGRect(origin: .zero, size: size)
        return drawing.strokes.compactMap { stroke -> PKStroke? in
            guard stroke.renderBounds.intersects(cell) else { return nil }
            var placed = stroke
            if !cell.contains(stroke.renderBounds) {
                // A mask is in the stroke's own space, before its transform.
                var border = stroke.transform.inverted()
                var shown = CGPath(rect: cell, transform: &border)
                if let mask = stroke.mask { shown = mask.cgPath.intersection(shown, using: mask.usesEvenOddFillRule ? .evenOdd : .winding) }
                guard !shown.isEmpty else { return nil }
                placed.mask = UIBezierPath(cgPath: shown)
            }
            placed.transform = stroke.transform.concatenating(toPage)
            return placed
        }
    }
}

extension PageItem {
    /// From the own points of the table it holds to the page's, as `TableArt` draws it: one scale both ways, from the top
    /// left corner, turned with the item.
    func placement(of table: PageTable) -> CGAffineTransform {
        let scale = table.scale(in: size)
        return CGAffineTransform(scaleX: scale, y: scale).concatenating(placement)
    }

    /// The ink its table's cells name, row by row from the top. None for anything but a readable table.
    var cellInk: [CellInk] {
        guard let table else { return [] }
        let toPage = placement(of: table)
        return table.places.compactMap { place -> CellInk? in
            guard let file = place.cell.ink, !place.rect.isEmpty else { return nil }
            return CellInk(file: file, size: place.rect.size,
                           toPage: CGAffineTransform(translationX: place.rect.minX, y: place.rect.minY).concatenating(toPage))
        }
    }
}

extension NotebookPage {
    /// The ink named by the cells of its tables, whether or not it can be read.
    var cellInk: [CellInk] { hasItems ? items.flatMap(\.cellInk) : [] }

    /// The page's ink with the ink of its tables' cells added where it lies, in the space the page's ink is in.
    /// `ink` itself when no cell has any that can be read.
    func writing(with ink: PKDrawing, assets: URL) -> PKDrawing {
        // The items of a piece of a whiteboard have moved by its cut, but its ink hasn't.
        let back = CGAffineTransform(translationX: inkRect.minX, y: inkRect.minY)
        let added = cellInk.flatMap { cell -> [PKStroke] in
            var cell = cell
            cell.toPage = cell.toPage.concatenating(back)
            return cell.strokes(assets: assets)
        }
        return added.isEmpty ? ink : PKDrawing(strokes: ink.strokes + added)
    }
}

private extension PageTable.Cell {
    var words: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}
