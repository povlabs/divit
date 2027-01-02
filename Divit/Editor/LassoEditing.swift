import PencilKit

/// Changes to what the lasso holds, ink and objects together, each one undo step.
extension NotebookDocument {
    /// One undo step. `change` and `frames` are in stack points. Returns what is selected afterwards; nil when nothing was changed.
    @discardableResult
    func changeLasso(_ selection: LassoSelection, by change: CGAffineTransform, copying: Bool = false, frames: [UUID: CGRect]) -> LassoSelection? {
        guard let held = held(selection), Set(held.ink.keys).union(held.objects.keys).allSatisfy({ frames[$0] != nil }),
              !held.hasObjects || change.isEven else { return nil }
        let allowed = PageLasso.allowed(change, for: held, pages: pages)
        guard copying || !(allowed.isMove && abs(allowed.tx) + abs(allowed.ty) < 1e-6) else { return nil }
        var drawings: [UUID: PKDrawing] = [:]
        for page in pages where frames[page.id] != nil { drawings[page.id] = loadedInk(page.id) }
        let ink = InkLasso.changed(held.ink, by: allowed, copying: copying, drawings: drawings, frames: frames)
        let objects = PageLasso.changed(held.objects, by: allowed, copying: copying, pages: pages, loaded: Set(drawings.keys), frames: frames)
        let name = Self.actionName(for: allowed, copying: copying, hasObjects: held.hasObjects)
        guard updateParts(ink: ink.drawings, items: objects.items, actionName: name) else { return nil }
        return LassoSelection(ink: ink.selection, objects: objects.objects)
    }

    /// One undo step. False when nothing was changed.
    @discardableResult
    func deleteLasso(_ selection: LassoSelection) -> Bool {
        guard let held = held(selection) else { return false }
        var drawings: [UUID: PKDrawing] = [:], items: [UUID: [PageItem]] = [:]
        for page in pages {
            if held.ink[page.id] != nil { drawings[page.id] = loadedInk(page.id) }
            if let ids = held.objects[page.id] { items[page.id] = page.items.filter { !ids.contains($0.id) } }
        }
        return updateParts(ink: InkLasso.removing(held.ink, from: drawings), items: items,
                           actionName: held.hasObjects ? String(localized: "Delete") : String(localized: "Delete Ink"))
    }

    /// The parts of a selection that are still on their pages. Nil when none are, or when it can't be changed whole:
    /// the notebook is read-only, a page is gone, or a page's caught ink isn't in memory.
    private func held(_ selection: LassoSelection) -> LassoSelection? {
        guard !isReadOnly else { return nil }
        var result = LassoSelection()
        for (pageID, places) in selection.ink where !places.isEmpty {
            guard index(of: pageID) != nil, let count = loadedInk(pageID)?.strokes.count else { return nil }
            let there = places.filter { (0..<count).contains($0) }
            if !there.isEmpty { result.ink[pageID] = there }
        }
        for (pageID, ids) in selection.objects where !ids.isEmpty {
            guard let index = index(of: pageID) else { return nil }
            let there = ids.intersection(pages[index].items.map(\.id))
            if !there.isEmpty { result.objects[pageID] = there }
        }
        return result.isEmpty ? nil : result
    }

    private static func actionName(for change: CGAffineTransform, copying: Bool, hasObjects: Bool) -> String {
        if hasObjects { return copying ? String(localized: "Duplicate") : String(localized: "Arrange") }
        if copying { return String(localized: "Duplicate Ink") }
        if change.isMove { return String(localized: "Move Ink") }
        return change.isEven && abs(change.angle) > 1e-9 ? String(localized: "Rotate Ink") : String(localized: "Resize Ink")
    }
}
