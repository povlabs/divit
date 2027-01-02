import PencilKit

/// Changes to what the lasso holds, ink and objects together, each one undo step.
extension NotebookDocument {
    /// One undo step. `change` and `frames` are in stack points. Returns what is selected afterwards; nil when nothing was changed.
    @discardableResult
    func changeLasso(_ selection: LassoSelection, by change: CGAffineTransform, copying: Bool = false, frames: [UUID: CGRect]) -> LassoSelection? {
        guard !isReadOnly, let held = held(selection, in: frames), !held.hasObjects || change.isEven else { return nil }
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
        guard !isReadOnly, let held = held(selection) else { return false }
        return remove(held, actionName: held.hasObjects ? String(localized: "Delete") : String(localized: "Delete Ink"))
    }

    private func remove(_ held: LassoSelection, actionName: String) -> Bool {
        var drawings: [UUID: PKDrawing] = [:], items: [UUID: [PageItem]] = [:]
        for page in pages {
            if held.ink[page.id] != nil { drawings[page.id] = loadedInk(page.id) }
            if let ids = held.objects[page.id] { items[page.id] = page.items.filter { !ids.contains($0.id) } }
        }
        return updateParts(ink: InkLasso.removing(held.ink, from: drawings), items: items, actionName: actionName)
    }

    /// The parts of a selection that are still on their pages. Nil when none are, or when it can't be had whole:
    /// a page is gone, or a page's caught ink isn't in memory.
    private func held(_ selection: LassoSelection) -> LassoSelection? {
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

    /// The same, and nil too when a page it is on has no frame.
    private func held(_ selection: LassoSelection, in frames: [UUID: CGRect]) -> LassoSelection? {
        guard let held = held(selection), Set(held.ink.keys).union(held.objects.keys).allSatisfy({ frames[$0] != nil }) else { return nil }
        return held
    }

    private static func actionName(for change: CGAffineTransform, copying: Bool, hasObjects: Bool) -> String {
        if hasObjects { return copying ? String(localized: "Duplicate") : String(localized: "Arrange") }
        if copying { return String(localized: "Duplicate Ink") }
        if change.isMove { return String(localized: "Move Ink") }
        return change.isEven && abs(change.angle) > 1e-9 ? String(localized: "Rotate Ink") : String(localized: "Resize Ink")
    }
}

// MARK: The clipboard

extension NotebookDocument {
    /// Ink alone goes through InkClipboard. False when nothing was copied.
    @discardableResult
    func copyLasso(_ selection: LassoSelection, frames: [UUID: CGRect]) async -> Bool {
        guard let held = held(selection, in: frames), let clipping = await withFiles(lifted(held, frames: frames)) else { return false }
        return LassoClipboard.copy(clipping)
    }

    /// One undo step. False when nothing was cut.
    @discardableResult
    func cutLasso(_ selection: LassoSelection, frames: [UUID: CGRect]) async -> Bool {
        guard !isReadOnly, let held = held(selection, in: frames) else { return false }
        let lifted = lifted(held, frames: frames), before = contents(under: held)
        return await performed { [self] in
            // The pages may have changed while the files were read.
            guard let clipping = await withFiles(lifted), !isSetAside, contents(under: held) == before, LassoClipboard.copy(clipping) else { return false }
            return remove(held, actionName: held.hasObjects ? String(localized: "Cut") : String(localized: "Cut Ink"))
        }
    }

    /// One undo step, its middle at `point` in the page's own points and kept on the page where it fits. Returns what was pasted.
    @discardableResult
    func pasteLasso(_ clipping: LassoClipping, onPage pageID: UUID, at point: CGPoint) async -> LassoSelection? {
        guard !isReadOnly, clipping.isWhole, index(of: pageID) != nil else { return nil }
        return await performed { [self] in
            let needed = clipping.neededFiles
            guard let names = try? await package.takeAssets(clipping.files.filter { needed.contains($0.key) }) else { return nil }
            if !clipping.ink.strokes.isEmpty { _ = await ink(pageID) }
            return place(clipping, naming: names, onPage: pageID, at: point)
        }
    }

    private func place(_ clipping: LassoClipping, naming names: [String: String], onPage pageID: UUID, at point: CGPoint) -> LassoSelection? {
        guard !isSetAside, let index = index(of: pageID) else { return nil }
        let page = pages[index], move = InkClipboard.move(clipping.bounds, to: point, onPageOf: page.size)
        var result = LassoSelection(), ink: [UUID: PKDrawing] = [:], items: [UUID: [PageItem]] = [:]
        if !clipping.ink.strokes.isEmpty {
            guard let strokes = loadedInk(pageID)?.strokes else { return nil }
            let all = strokes + InkClipboard.copies(of: clipping.ink, moved: move)
            ink[pageID] = PKDrawing(strokes: all)
            result.ink[pageID] = Array(strokes.count..<all.count)
        }
        if !clipping.items.isEmpty {
            var groups: [UUID: UUID] = [:]
            let copies = clipping.items.map { item in
                var copy = item.copied(groups: &groups).renamingFile(names)
                let middle = item.center.applying(move)
                // As with a move, an object's middle always stays on the page.
                copy.center = CGPoint(x: min(max(middle.x, 0), page.size.width), y: min(max(middle.y, 0), page.size.height))
                return copy
            }
            items[pageID] = page.items + copies
            result.objects[pageID] = Set(copies.map(\.id))
        }
        let name = result.hasObjects ? String(localized: "Paste") : String(localized: "Paste Ink")
        return updateParts(ink: ink, items: items, actionName: name) ? result : nil
    }

    /// Copies of the held parts in stack points, so parts from two pages keep their distance. The files are still to be read.
    private func lifted(_ held: LassoSelection, frames: [UUID: CGRect]) -> LassoClipping {
        var strokes: [PKStroke] = [], items: [PageItem] = []
        for page in pages {
            guard let origin = frames[page.id]?.origin else { continue }
            let onStack = CGAffineTransform(translationX: origin.x, y: origin.y)
            if let places = held.ink[page.id], let drawing = loadedInk(page.id) {
                strokes += drawing.keepingStrokes(at: Set(places)).strokes.map { stroke in
                    var moved = stroke
                    moved.transform = stroke.transform.concatenating(onStack)
                    return moved
                }
            }
            if let ids = held.objects[page.id] {
                items += page.items.filter { ids.contains($0.id) }.map { item in
                    var moved = item
                    moved.center = item.center.applying(onStack)
                    return moved
                }
            }
        }
        return LassoClipping(ink: PKDrawing(strokes: strokes), items: items, files: [:])
    }

    /// Nil when a file can't be read, or the clipping couldn't be pasted for another reason.
    private func withFiles(_ clipping: LassoClipping) async -> LassoClipping? {
        guard let files = await package.assetContents(clipping.neededFiles) else { return nil }
        var whole = clipping
        whole.files = files
        return whole.isWhole ? whole : nil
    }

    /// Equal for as long as the pages a selection is on stay as they are.
    private struct Contents: Equatable {
        var ink: [UUID: Int] = [:]
        var items: [UUID: [PageItem]] = [:]
    }

    private func contents(under held: LassoSelection) -> Contents {
        var result = Contents()
        for pageID in held.ink.keys where loadedInk(pageID) != nil { result.ink[pageID] = inkVersion(pageID) }
        for page in pages where held.objects[page.id] != nil { result.items[page.id] = page.items }
        return result
    }

    /// Does work that closing the notebook waits for, and returns what came of it.
    private func performed<Result: Sendable>(_ work: @escaping @MainActor () async -> Result) async -> Result {
        await withCheckedContinuation { continuation in
            perform { continuation.resume(returning: await work()) }
        }
    }
}
