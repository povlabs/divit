import XCTest
import PencilKit
@testable import Divit

private final class InkListener: InkObserver {
    var replaced: [UUID] = []
    func document(_ document: NotebookDocument, didReplaceInkOf pageID: UUID) { replaced.append(pageID) }
}

/// Ink and objects changed together by the lasso, each change as one undo step.
@MainActor
final class LassoEditingTests: XCTestCase {
    private let paper = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter)
    private let middle = CGPoint(x: 316, y: 316)
    private let shift = CGAffineTransform(translationX: 30, y: -20)

    private func line(y: CGFloat) -> PKStroke { stroke(from: CGPoint(x: 100, y: y), to: CGPoint(x: 300, y: y)) }

    private var picture: PageItem {
        PageItem(content: .image(file: "a.png"), center: CGPoint(x: 300, y: 300), size: CGSize(width: 120, height: 80), rotation: 0.4)
    }

    private var sticker: PageItem {
        PageItem(content: .sticker(Sticker.star.rawValue), center: CGPoint(x: 200, y: 400), size: CGSize(width: 60, height: 60))
    }

    private var label: PageItem {
        PageItem(content: .text(TextBox(string: "Label")), center: CGPoint(x: 350, y: 450), size: CGSize(width: 160, height: 30)).fittedToText()
    }

    private func page(_ items: [PageItem], unreadable: Bool = false) -> NotebookPage {
        var page = paper.newPage()
        if unreadable { page.extra["items"] = .array([.string("from a newer version")]) }
        page.items = items
        return page
    }

    /// The pages one under another, as the stack lays them.
    private func frames(_ document: NotebookDocument) -> [UUID: CGRect] {
        Dictionary(uniqueKeysWithValues: document.pages.enumerated().map { ($1.id, CGRect(x: 16, y: 16 + 808 * CGFloat($0), width: 612, height: 792)) })
    }

    /// A notebook opened from disk, with the ink of the pages at `loading` in memory; of all of them when nil.
    private func open(_ pages: [NotebookPage], ink: [Int: [PKStroke]] = [:], loading: [Int]? = nil, readOnly: Bool = false) async throws -> NotebookDocument {
        let root = temporaryRoot(self)
        var manifest = NotebookManifest(title: "Notes", defaults: paper, pages: pages)
        let package = NotebookPackage(root: root, id: manifest.id)
        try await package.create(manifest)
        let drawings = Dictionary(uniqueKeysWithValues: ink.map { (pages[$0].id, PKDrawing(strokes: $1)) })
        _ = try await package.write(SaveSnapshot(manifest: manifest, ink: drawings))
        if readOnly {
            manifest.schemaVersion = 99
            try ManifestCodec.encode(manifest).write(to: package.manifestURL)
        }
        let document = try await NotebookDocument.open(manifest.id, root: root)
        XCTAssertEqual(document.isReadOnly, readOnly)
        document.undoManager.groupsByEvent = false
        for index in loading ?? Array(pages.indices) { _ = await document.ink(pages[index].id) }
        return document
    }

    private func step<Result>(_ document: NotebookDocument, _ change: () -> Result) -> Result {
        document.undoManager.beginUndoGrouping()
        defer { document.undoManager.endUndoGrouping() }
        return change()
    }

    private struct Contents {
        var items: [JSONValue?]
        var ink: [PKDrawing?]
    }

    private func contents(_ document: NotebookDocument) -> Contents {
        Contents(items: document.pages.map { $0.extra["items"] }, ink: document.pages.map { document.loadedInk($0.id) })
    }

    private func isSame(_ one: Contents, _ other: Contents) -> Bool {
        one.items == other.items && one.ink.count == other.ink.count && zip(one.ink, other.ink).allSatisfy { pair in
            guard let was = pair.0, let now = pair.1 else { return pair.0 == nil && pair.1 == nil }
            return InkLasso.sameStrokes(was, now)
        }
    }

    private func resizing(by factor: CGFloat, about point: CGPoint) -> CGAffineTransform {
        InkBox(center: point, size: CGSize(width: 1, height: 1)).stretching(by: CGSize(width: factor, height: factor), holding: point)
    }

    private func assertNear(_ one: CGPoint, _ other: CGPoint, within accuracy: CGFloat = 0.001, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(one.x, other.x, accuracy: accuracy, message, line: line)
        XCTAssertEqual(one.y, other.y, accuracy: accuracy, message, line: line)
    }

    // MARK: Move, resize and turn

    func testEveryPartChangesByTheSameAmount() async throws {
        let objects = [picture, sticker, label]
        let changes: [(name: String, change: CGAffineTransform, factor: CGFloat, turn: CGFloat)] = [
            ("moved", shift, 1, 0), ("larger", resizing(by: 1.4, about: middle), 1.4, 0),
            ("smaller", resizing(by: 0.8, about: middle), 0.8, 0), ("turned", InkBox.turning(by: 0.5, about: middle), 1, 0.5)
        ]
        for (name, change, factor, turn) in changes {
            let document = try await open([page(objects)], ink: [0: [line(y: 200)]])
            let id = document.pages[0].id, before = document.pages[0].items
            let old = try XCTUnwrap(document.loadedInk(id)).strokes[0].renderBounds
            let selection = LassoSelection(ink: [id: [0]], objects: [id: Set(before.map(\.id))])
            let after = step(document) { document.changeLasso(selection, by: change, frames: frames(document)) }
            XCTAssertEqual(after, selection, name)

            func place(_ point: CGPoint) -> CGPoint {
                let moved = CGPoint(x: point.x + 16, y: point.y + 16).applying(change)
                return CGPoint(x: moved.x - 16, y: moved.y - 16)
            }
            let items = document.pages[0].items
            XCTAssertEqual(items.map(\.id), before.map(\.id), "each keeps its place in the stack")
            for (was, now) in zip(before, items) {
                assertNear(now.center, place(was.center), name)
                XCTAssertEqual(now.size.width, was.size.width * factor, accuracy: 0.001, name)
                XCTAssertEqual(now.rotation, was.rotation + turn, accuracy: 0.001, name)
                if let type = was.text?.fontSize {
                    XCTAssertEqual(try XCTUnwrap(now.text?.fontSize), type * factor, accuracy: 0.001, name)
                } else {
                    XCTAssertEqual(now.size.height, was.size.height * factor, accuracy: 0.001, name)
                }
            }
            let new = try XCTUnwrap(document.loadedInk(id)).strokes[0]
            assertNear(CGPoint(x: new.renderBounds.midX, y: new.renderBounds.midY), place(CGPoint(x: old.midX, y: old.midY)), within: 3, name)
            XCTAssertEqual(new.transform.factor, factor, accuracy: 0.001, name)
            XCTAssertEqual(new.transform.angle, turn, accuracy: 0.001, name)
            XCTAssertEqual(document.undoManager.undoActionName, String(localized: "Arrange"))
        }
    }

    func testTheWholeSelectionStopsAtTheFirstLimit() async throws {
        let document = try await open([page([picture, sticker, label])], ink: [0: [line(y: 200)]])
        let id = document.pages[0].id, before = document.pages[0].items, ids = before.map(\.id)
        let all = LassoSelection(ink: [id: [0]], objects: [id: Set(ids)]), pictures = LassoSelection(objects: [id: Set(ids.prefix(2))])
        let type = TextBox.fontSizes.lowerBound / 17
        for (selection, asked, held) in [(all, 0.01, type), (pictures, 0.01, 0.4), (all, 100, 1188 / 160), (all, 0.9, 0.9)] as [(LassoSelection, CGFloat, CGFloat)] {
            let allowed = PageLasso.allowed(resizing(by: asked, about: middle), for: selection, pages: document.pages)
            XCTAssertEqual(allowed.factor, held, accuracy: 0.0001)
            assertNear(middle.applying(allowed), middle, "the point it is resized about stays still")
        }
        let both = resizing(by: 0.01, about: middle).concatenating(InkBox.turning(by: 0.5, about: middle))
        let turned = PageLasso.allowed(both, for: all, pages: document.pages)
        XCTAssertEqual(turned.factor, type, accuracy: 0.0001)
        XCTAssertEqual(turned.angle, 0.5, accuracy: 0.0001)
        assertNear(middle.applying(turned), middle)
        XCTAssertEqual(PageLasso.allowed(shift, for: all, pages: document.pages), shift)
        XCTAssertEqual(PageLasso.allowed(resizing(by: 0.01, about: middle), for: LassoSelection(ink: [id: [0]]), pages: document.pages).factor, 0.01, accuracy: 0.0001,
                       "ink alone has no limit here")

        let after = step(document) { document.changeLasso(all, by: resizing(by: 0.01, about: middle), frames: frames(document)) }
        XCTAssertEqual(after, all)
        for (was, now) in zip(before, document.pages[0].items) {
            XCTAssertEqual(now.size.width / was.size.width, type, accuracy: 0.0001)
            let center = CGPoint(x: 300 + (was.center.x - 300) * type, y: 300 + (was.center.y - 300) * type)
            assertNear(now.center, center)
        }
        XCTAssertEqual(try XCTUnwrap(document.pages[0].items[2].text).fontSize, TextBox.fontSizes.lowerBound, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(document.loadedInk(id)).strokes[0].transform.factor, type, accuracy: 0.0001)

        let settled = contents(document)
        XCTAssertNil(document.changeLasso(all, by: resizing(by: 0.5, about: middle), frames: frames(document)), "already at the limit")
        XCTAssertTrue(isSame(contents(document), settled))
    }

    func testAnObjectAlreadyPastALimitStillMoves() async throws {
        let tiny = PageItem(content: .image(file: "a.png"), center: CGPoint(x: 300, y: 300), size: CGSize(width: 10, height: 10))
        let document = try await open([page([tiny])])
        let id = document.pages[0].id, selection = LassoSelection(objects: [id: [tiny.id]])
        XCTAssertNotNil(step(document) { document.changeLasso(selection, by: shift, frames: frames(document)) })
        XCTAssertEqual(document.pages[0].items[0].size, tiny.size)
        assertNear(document.pages[0].items[0].center, CGPoint(x: 330, y: 280))
    }

    func testAnObjectIsNotStretchedOneWay() async throws {
        let document = try await open([page([picture])], ink: [0: [line(y: 200)]])
        let id = document.pages[0].id, before = contents(document)
        let wider = CGAffineTransform(scaleX: 1.5, y: 1)
        for selection in [LassoSelection(ink: [id: [0]], objects: [id: [document.pages[0].items[0].id]]), LassoSelection(objects: [id: [document.pages[0].items[0].id]])] {
            XCTAssertNil(document.changeLasso(selection, by: wider, frames: frames(document)))
            XCTAssertNil(document.changeLasso(selection, by: wider, copying: true, frames: frames(document)))
            XCTAssertTrue(PageLasso.allowed(wider, for: selection, pages: document.pages).isIdentity)
        }
        XCTAssertTrue(isSame(contents(document), before))
        XCTAssertFalse(document.undoManager.canUndo)
    }

    // MARK: Undo

    /// Changes a selection, with the frames of the pages, and tells whether anything was changed.
    private typealias Change = @MainActor (NotebookDocument, LassoSelection, [UUID: CGRect]) -> Bool

    func testEachChangeIsOneUndoStep() async throws {
        let changes: [(name: String, change: Change)] = [
            ("moved", { document, selection, frames in
                document.changeLasso(selection, by: CGAffineTransform(translationX: 30, y: -20), frames: frames) != nil
            }),
            ("moved on a page", { document, selection, frames in
                document.changeLasso(selection, by: CGAffineTransform(translationX: 0, y: 808), frames: frames) != nil
            }),
            ("resized", { document, selection, frames in
                document.changeLasso(selection, by: CGAffineTransform(scaleX: 1.1, y: 1.1), frames: frames) != nil
            }),
            ("turned", { document, selection, frames in
                document.changeLasso(selection, by: InkBox.turning(by: 0.3, about: CGPoint(x: 316, y: 800)), frames: frames) != nil
            }),
            ("duplicated", { document, selection, frames in
                document.changeLasso(selection, by: CGAffineTransform(translationX: 18, y: 18), copying: true, frames: frames) != nil
            }),
            ("deleted", { document, selection, _ in document.deleteLasso(selection) })
        ]
        for (name, change) in changes {
            let document = try await open([page([picture, sticker], unreadable: true), page([label]), page([])], ink: [0: [line(y: 200), line(y: 500)], 1: [line(y: 300)]])
            let ids = document.pages.map(\.id), before = contents(document)
            let selection = LassoSelection(ink: [ids[0]: [1], ids[1]: [0]],
                                           objects: [ids[0]: [document.pages[0].items[0].id], ids[1]: [document.pages[1].items[0].id]])
            XCTAssertTrue(step(document) { change(document, selection, frames(document)) }, name)
            let after = contents(document)
            XCTAssertFalse(isSame(after, before), name)
            XCTAssertEqual(after.items[0]?.arrayValue?.first, .string("from a newer version"), name)

            document.undoManager.undo()
            XCTAssertTrue(isSame(contents(document), before), "\(name), undone")
            XCTAssertFalse(document.undoManager.canUndo, "\(name) in one step")
            document.undoManager.redo()
            XCTAssertTrue(isSame(contents(document), after), "\(name), redone")
            XCTAssertFalse(document.undoManager.canRedo, name)

            let listener = InkListener()
            document.inkObserver = listener
            document.takeSteps(-1)
            XCTAssertTrue(isSame(contents(document), before), "\(name), undone by a held Undo")
            XCTAssertEqual(listener.replaced.count, Set(listener.replaced).count, "the canvas is told once of each page")
            XCTAssertFalse(listener.replaced.isEmpty, name)
            document.takeSteps(1)
            XCTAssertTrue(isSame(contents(document), after), "\(name), redone by a held Redo")
        }
    }

    // MARK: Duplicate and delete

    func testCopiesAreObjectsOfTheirOwnAndAreSelected() async throws {
        var dated = label
        dated.raw["agenda"] = .bool(true)
        let document = try await open([page([picture, sticker, dated])], ink: [0: [line(y: 200), line(y: 500)]])
        let id = document.pages[0].id, before = document.pages[0].items
        let selection = LassoSelection(ink: [id: [0]], objects: [id: [before[0].id, before[2].id]])
        let after = try XCTUnwrap(step(document) { document.changeLasso(selection, by: shift, copying: true, frames: frames(document)) })
        let items = document.pages[0].items, copies = Array(items.dropFirst(3))
        XCTAssertEqual(Array(items.prefix(3)), before, "the originals stay as they were")
        XCTAssertEqual(copies.map(\.content), [before[0].content, before[2].content])
        XCTAssertEqual(Set(items.map(\.id)).count, 5)
        XCTAssertNil(copies[1].raw["agenda"])
        assertNear(copies[0].center, CGPoint(x: 330, y: 280))
        XCTAssertEqual(after, LassoSelection(ink: [id: [2]], objects: [id: Set(copies.map(\.id))]))
        let strokes = try XCTUnwrap(document.loadedInk(id)).strokes
        XCTAssertEqual(strokes.count, 3)
        XCTAssertEqual(strokes[0].renderBounds.midY, 200, accuracy: 2)
        XCTAssertEqual(strokes[2].renderBounds.midY, 180, accuracy: 2)
        XCTAssertEqual(document.undoManager.undoActionName, String(localized: "Duplicate"))
    }

    func testCopiesOfAGroupAreAGroupOfTheirOwn() async throws {
        let group = UUID(), other = UUID()
        var one = picture, two = sticker, three = label
        one.group = group
        two.group = group
        three.group = other
        let loose = PageItem(content: .sticker(Sticker.star.rawValue), center: CGPoint(x: 100, y: 100), size: CGSize(width: 60, height: 60))
        let document = try await open([page([one, two, three, loose])])
        let id = document.pages[0].id
        let selection = LassoSelection(objects: [id: Set(document.pages[0].items.map(\.id))])
        XCTAssertNotNil(step(document) { document.changeLasso(selection, by: shift, copying: true, frames: frames(document)) })
        let groups = document.pages[0].items.map(\.group)
        XCTAssertEqual(Array(groups.prefix(4)), [group, group, other, nil])
        let copied = try XCTUnwrap(groups[4])
        XCTAssertEqual(groups[5], copied)
        XCTAssertNotNil(groups[6])
        XCTAssertEqual(Set([group, other, copied, groups[6]]).count, 4)
        XCTAssertNil(groups[7])
    }

    func testDeletingTakesOnlyWhatIsSelected() async throws {
        let document = try await open([page([picture, sticker, label]), page([sticker, picture])], ink: [0: [line(y: 100), line(y: 200), line(y: 300)], 1: [line(y: 400)]])
        let first = document.pages[0], second = document.pages[1]
        let selection = LassoSelection(ink: [first.id: [1], second.id: [0]], objects: [first.id: [first.items[1].id], second.id: [second.items[0].id]])
        XCTAssertTrue(step(document) { document.deleteLasso(selection) })
        XCTAssertEqual(document.pages[0].items, [first.items[0], first.items[2]])
        XCTAssertEqual(document.pages[1].items, [second.items[1]])
        let left = try XCTUnwrap(document.loadedInk(first.id)).strokes.map(\.renderBounds.midY)
        XCTAssertEqual(left.count, 2)
        XCTAssertEqual(left[0], 100, accuracy: 2)
        XCTAssertEqual(left[1], 300, accuracy: 2)
        XCTAssertEqual(document.loadedInk(second.id)?.strokes.count, 0)
        XCTAssertEqual(document.undoManager.undoActionName, String(localized: "Delete"))
        XCTAssertFalse(document.deleteLasso(LassoSelection(objects: [first.id: [first.items[1].id]])), "it is gone already")
        XCTAssertFalse(document.deleteLasso(LassoSelection()))
    }

    // MARK: Across pages

    func testPartsGoToThePageTheyLandOn() async throws {
        let document = try await open([page([picture, sticker, label]), page([sticker])], ink: [0: [line(y: 200), line(y: 500)], 1: [line(y: 100)]])
        let first = document.pages[0], second = document.pages[1]
        let selection = LassoSelection(ink: [first.id: [0]], objects: [first.id: [first.items[0].id, first.items[2].id]])
        let after = step(document) { document.changeLasso(selection, by: CGAffineTransform(translationX: 10, y: 828), frames: frames(document)) }
        XCTAssertEqual(after, LassoSelection(ink: [second.id: [1]], objects: [second.id: [first.items[0].id, first.items[2].id]]))
        XCTAssertEqual(document.pages[0].items, [first.items[1]])
        let items = document.pages[1].items
        XCTAssertEqual(items.map(\.id), [second.items[0].id, first.items[0].id, first.items[2].id], "on top of what was there")
        assertNear(items[1].center, CGPoint(x: 310, y: 320))
        XCTAssertEqual(items[1].size, first.items[0].size)
        XCTAssertEqual(document.loadedInk(first.id)?.strokes.count, 1)
        XCTAssertEqual(try XCTUnwrap(document.loadedInk(second.id)).strokes[1].renderBounds.midY, 220, accuracy: 2)
    }

    func testAnObjectsMiddleStaysOnAPage() async throws {
        let document = try await open([page([picture]), page([sticker])], loading: [0])
        let first = document.pages[0], id = first.items[0].id, selection = LassoSelection(objects: [first.id: [id]])
        for (delta, center) in [(CGPoint(x: -900, y: 0), CGPoint(x: 0, y: 300)), (CGPoint(x: 900, y: -900), CGPoint(x: 612, y: 0)),
                                (CGPoint(x: 0, y: 808), CGPoint(x: 300, y: 792))] {
            XCTAssertEqual(step(document) { document.changeLasso(selection, by: CGAffineTransform(translationX: delta.x, y: delta.y), frames: frames(document)) }, selection)
            assertNear(document.pages[0].items[0].center, center)
            document.undoManager.undo()
        }
        XCTAssertEqual(document.pages[1].items.count, 1, "a page whose ink isn't in memory isn't added to")
        _ = await document.ink(document.pages[1].id)
        XCTAssertNotNil(step(document) { document.changeLasso(selection, by: CGAffineTransform(translationX: 0, y: 5000), frames: frames(document)) })
        XCTAssertEqual(document.pages[0].items, [])
        assertNear(document.pages[1].items[1].center, CGPoint(x: 300, y: 792), "past the last page it stays at its foot")
    }

    // MARK: Refusals

    func testNothingChangesWhenTheWholeCannot() async throws {
        let pages = [page([picture]), page([sticker])], ink = [0: [line(y: 200)], 1: [line(y: 300)]]
        let selection = LassoSelection(ink: [pages[0].id: [0], pages[1].id: [0]], objects: [pages[0].id: [pages[0].items[0].id], pages[1].id: [pages[1].items[0].id]])
        for (name, document) in [("read-only", try await open(pages, ink: ink, readOnly: true)), ("ink not in memory", try await open(pages, ink: ink, loading: [0]))] {
            let before = contents(document)
            XCTAssertNil(document.changeLasso(selection, by: shift, frames: frames(document)), name)
            XCTAssertNil(document.changeLasso(selection, by: resizing(by: 1.2, about: middle), frames: frames(document)), name)
            XCTAssertNil(document.changeLasso(selection, by: shift, copying: true, frames: frames(document)), name)
            XCTAssertFalse(document.deleteLasso(selection), name)
            XCTAssertTrue(isSame(contents(document), before), name)
            XCTAssertFalse(document.undoManager.canUndo, name)
        }
    }

    // MARK: Saving

    func testMovedPartsKeepAllTheirData() async throws {
        var cropped = picture, badge = sticker
        cropped.crop = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        badge.layer = UUID()
        badge.group = UUID()
        badge.raw["glow"] = .object(["strength": .number(3)])
        var box = TextBox(string: "Milk\nEggs")
        box.isBold = true
        box.isItalic = true
        box.face = .serif
        box.tint = .plum
        box.alignment = .center
        box.list = .check
        box.highlight = .green
        box.checked = [1]
        let styled = PageItem(content: .text(box), center: CGPoint(x: 350, y: 450), size: CGSize(width: 160, height: 30)).fittedToText()
        let document = try await open([page([cropped, styled, badge])], ink: [0: [line(y: 200)]])
        let id = document.pages[0].id, before = document.pages[0].items
        XCTAssertNotNil(step(document) { document.changeLasso(LassoSelection(ink: [id: [0]], objects: [id: Set(before.map(\.id))]), by: shift, frames: frames(document)) })
        let saved = await document.flush()
        XCTAssertTrue(saved)

        let again = try await NotebookDocument.open(document.id, root: document.package.root)
        let items = again.pages[0].items
        XCTAssertEqual(items.count, 3)
        for (was, now) in zip(before, items) {
            assertNear(now.center, CGPoint(x: was.center.x + 30, y: was.center.y - 20))
            func unplaced(_ item: PageItem) -> [String: JSONValue]? { item.json.objectValue?.filter { $0.key != "x" && $0.key != "y" } }
            XCTAssertEqual(unplaced(now), unplaced(was))
        }
        XCTAssertEqual(items[1].text, box)
        XCTAssertEqual(items[2].raw["glow"], badge.raw["glow"])
        let ink = await again.ink(id)
        XCTAssertEqual(ink.strokes.count, 1)
        XCTAssertEqual(ink.strokes[0].renderBounds.midY, 180, accuracy: 2)
    }

    // MARK: The box

    func testTheBoxGoesRoundInkAndObjects() async throws {
        let document = try await open([page([picture, sticker])], ink: [0: [line(y: 100)]])
        let id = document.pages[0].id, items = document.pages[0].items, frames = frames(document)
        let drawings = [id: try XCTUnwrap(document.loadedInk(id))]
        func box(_ selection: LassoSelection, turn: CGFloat = 0) -> InkBox? {
            PageLasso.box(of: selection, turn: turn, pages: document.pages, drawings: drawings, frames: frames)
        }
        XCTAssertNil(box(LassoSelection()))
        XCTAssertEqual(box(LassoSelection(ink: [id: [0]])), InkLasso.box(of: [id: [0]], drawings: drawings, frames: frames), "ink alone has the box it has today")

        let upright = try XCTUnwrap(box(LassoSelection(objects: [id: [items[1].id]])))
        assertNear(upright.center, CGPoint(x: 216, y: 416))
        XCTAssertEqual(upright.size.width, 60, accuracy: 0.001)
        let fitted = try XCTUnwrap(box(LassoSelection(objects: [id: [items[0].id]]), turn: 0.4))
        assertNear(fitted.center, middle)
        XCTAssertEqual(fitted.size.width, 120, accuracy: 0.001, "a box turned with its picture fits it")
        XCTAssertEqual(fitted.size.height, 80, accuracy: 0.001)

        let all = try XCTUnwrap(box(LassoSelection(ink: [id: [0]], objects: [id: Set(items.map(\.id))]))).bounds
        let ink = try XCTUnwrap(InkLasso.bounds(of: [id: [0]], drawings: drawings, frames: frames))
        XCTAssertEqual(all.minY, ink.minY, accuracy: 0.001)
        XCTAssertEqual(all.maxY, 446, accuracy: 0.001)
    }

    // MARK: Ink alone

    func testInkAloneChangesAsItDoesToday() async throws {
        let changes: [(name: String, change: CGAffineTransform, copying: Bool)] = [
            ("Move Ink", shift, false), ("Move Ink", CGAffineTransform(translationX: 0, y: 808), false),
            ("Resize Ink", resizing(by: 0.01, about: middle), false), ("Resize Ink", CGAffineTransform(scaleX: 1.5, y: 1), false),
            ("Rotate Ink", InkBox.turning(by: 0.5, about: middle), false), ("Duplicate Ink", CGAffineTransform(translationX: 18, y: 18), true)
        ]
        for (name, change, copying) in changes {
            let document = try await open([page([picture]), page([])], ink: [0: [line(y: 200), line(y: 300), line(y: 500)], 1: [line(y: 100)]])
            let first = document.pages[0], second = document.pages[1].id, selection: InkSelection = [first.id: [0, 2]]
            let drawings = [first.id: try XCTUnwrap(document.loadedInk(first.id)), second: try XCTUnwrap(document.loadedInk(second))]
            let today = InkLasso.changed(selection, by: change, copying: copying, drawings: drawings, frames: frames(document))
            let after = step(document) { document.changeLasso(LassoSelection(ink: selection), by: change, copying: copying, frames: frames(document)) }
            XCTAssertEqual(after, LassoSelection(ink: today.selection), name)
            for (id, drawing) in drawings {
                XCTAssertTrue(InkLasso.sameStrokes(try XCTUnwrap(document.loadedInk(id)), today.drawings[id] ?? drawing), name)
            }
            XCTAssertEqual(document.pages[0].items, first.items)
            XCTAssertEqual(document.undoManager.undoActionName, name)
        }

        let document = try await open([page([picture])], ink: [0: [line(y: 200), line(y: 300)]])
        let id = document.pages[0].id, items = document.pages[0].items
        XCTAssertTrue(step(document) { document.deleteLasso(LassoSelection(ink: [id: [0]])) })
        XCTAssertEqual(document.loadedInk(id)?.strokes.count, 1)
        XCTAssertEqual(try XCTUnwrap(document.loadedInk(id)).strokes[0].renderBounds.midY, 300, accuracy: 2)
        XCTAssertEqual(document.pages[0].items, items)
        XCTAssertEqual(document.undoManager.undoActionName, "Delete Ink")
    }
}
