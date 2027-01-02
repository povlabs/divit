import Foundation
import CoreGraphics

/// Changing a table. Lengths are in the table's own points. A row is always tall enough for its words, and never
/// shrinks unless it is resized.
extension PageTable {
    static let minimumRowHeight: CGFloat = 24
    static let minimumColumnWidth: CGFloat = 40

    func cell(row: UUID, column: UUID) -> Cell? {
        cells.first { $0.row == row && $0.column == column }
    }

    // MARK: Rows and columns

    /// An index past either end is taken as that end. Returns the new row's ID.
    @discardableResult
    mutating func insertRow(at index: Int, height: CGFloat) -> UUID {
        rows.insertLine(at: index, length: Self.length(height, atLeast: Self.minimumRowHeight))
    }

    /// An index past either end is taken as that end. Returns the new column's ID.
    @discardableResult
    mutating func insertColumn(at index: Int, width: CGFloat) -> UUID {
        columns.insertLine(at: index, length: Self.length(width, atLeast: Self.minimumColumnWidth))
    }

    /// Takes its cells along. False, and nothing changed, for the last row or an ID that isn't there: a table with no
    /// height can't be read back.
    @discardableResult
    mutating func removeRow(_ id: UUID) -> Bool {
        guard rows.removeLine(id) else { return false }
        cells.removeAll { $0.row == id }
        return true
    }

    /// The same for a column.
    @discardableResult
    mutating func removeColumn(_ id: UUID) -> Bool {
        guard columns.removeLine(id) else { return false }
        cells.removeAll { $0.column == id }
        return true
    }

    /// `index` is the place it has once moved.
    mutating func moveRow(_ id: UUID, to index: Int) { rows.moveLine(id, to: index) }

    /// `index` is the place it has once moved.
    mutating func moveColumn(_ id: UUID, to index: Int) { columns.moveLine(id, to: index) }

    /// Stops at the smallest height, and at the height the row's words need. Ink it no longer has room for is kept.
    mutating func resizeRow(_ id: UUID, to height: CGFloat) {
        guard height.isFinite, let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].length = max(height, Self.minimumRowHeight, wordsHeight(ofRow: id))
    }

    /// Stops at the smallest width. Rows whose words no longer fit grow.
    mutating func resizeColumn(_ id: UUID, to width: CGFloat) {
        guard width.isFinite, let index = columns.firstIndex(where: { $0.id == id }) else { return }
        columns[index].length = max(width, Self.minimumColumnWidth)
        for row in rows { growRow(row.id, to: wordsHeight(ofRow: row.id)) }
    }

    // MARK: Cells

    mutating func setText(_ text: String, row: UUID, column: UUID) {
        updateCell(row: row, column: column) { $0.text = text }
        growRow(row, to: wordsHeight(ofRow: row))
    }

    /// `bottom` is how far down the ink reaches from the cell's top, in the table's own points. The row grows to it.
    mutating func setInk(_ file: String?, bottom: CGFloat, row: UUID, column: UUID) {
        guard updateCell(row: row, column: column, { $0.ink = file }), file != nil else { return }
        growRow(row, to: bottom)
    }

    /// False, and nothing changed, when the table has no such row or column. A cell left with nothing in it goes.
    @discardableResult
    private mutating func updateCell(row: UUID, column: UUID, _ change: (inout Cell) -> Void) -> Bool {
        guard rows.contains(where: { $0.id == row }), columns.contains(where: { $0.id == column }) else { return false }
        let index = cells.firstIndex { $0.row == row && $0.column == column }
        var cell = index.map { cells[$0] } ?? Cell(row: row, column: column)
        change(&cell)
        switch (index, cell.isEmpty) {
        case (let index?, true): cells.remove(at: index)
        case (let index?, false): cells[index] = cell
        case (nil, true): break
        case (nil, false): cells.append(cell)
        }
        return true
    }

    // MARK: Heights

    private mutating func growRow(_ id: UUID, to height: CGFloat) {
        guard height.isFinite, let index = rows.firstIndex(where: { $0.id == id }), rows[index].length < height else { return }
        rows[index].length = height
    }

    /// What the tallest words in the row need, wrapped at their columns' widths as a plain text box draws them.
    private func wordsHeight(ofRow id: UUID) -> CGFloat {
        cells.filter { $0.row == id && !$0.text.isEmpty }.compactMap { cell in
            columns.first { $0.id == cell.column }.map { TextBox(string: cell.text).height(width: $0.length) }
        }.max() ?? 0
    }

    private static func length(_ length: CGFloat, atLeast minimum: CGFloat) -> CGFloat {
        length.isFinite ? max(length, minimum) : minimum
    }
}

private extension [PageTable.Line] {
    mutating func insertLine(at index: Int, length: CGFloat) -> UUID {
        let line = PageTable.Line(length: length)
        insert(line, at: Swift.min(Swift.max(index, 0), count))
        return line.id
    }

    mutating func removeLine(_ id: UUID) -> Bool {
        guard count > 1, let index = firstIndex(where: { $0.id == id }) else { return false }
        remove(at: index)
        return true
    }

    mutating func moveLine(_ id: UUID, to index: Int) {
        guard let old = firstIndex(where: { $0.id == id }) else { return }
        let line = remove(at: old)
        insert(line, at: Swift.min(Swift.max(index, 0), count))
    }
}

extension PageItem {
    /// Changes the table and keeps its scale and its top left corner on the page, turned or not. Does nothing for
    /// anything but a readable table, or when the change would leave it with no width or height.
    mutating func updateTable(_ change: (inout PageTable) -> Void) {
        guard let before = table else { return }
        var after = before
        change(&after)
        let old = before.size, new = after.size
        guard after != before, new.width > 0, new.height > 0 else { return }
        // A ratio of 1 leaves the size exactly as it was.
        let width = old.width > 0 ? size.width * (new.width / old.width) : new.width
        let height = old.height > 0 ? size.height * (new.height / old.height) : new.height
        table = after
        self = resized(to: CGSize(width: width, height: height))
    }
}
