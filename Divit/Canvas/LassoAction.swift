/// Something that can be done to what the lasso holds.
enum LassoAction: CaseIterable, Sendable {
    /// `stretch` is one way only; `resize` is even.
    case move, resize, stretch, rotate, cut, copy, duplicate, delete, colour, width, turnIntoText, makeFlashcard

    /// Only what works on every part of the selection. Empty for an empty selection.
    static func offered(for selection: LassoSelection, isReadOnly: Bool = false) -> Set<LassoAction> {
        if selection.isEmpty { return [] }
        if selection.hasObjects { return isReadOnly ? [.copy] : [.move, .resize, .rotate, .cut, .copy, .duplicate, .delete] }
        // The ink card keeps Cut, Duplicate and Delete in a read-only notebook, where they do nothing.
        return isReadOnly ? [.cut, .copy, .duplicate, .delete, .turnIntoText, .makeFlashcard] : Set(allCases)
    }
}
