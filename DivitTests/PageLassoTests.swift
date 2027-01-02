import XCTest
import PencilKit
@testable import Divit

/// What the lasso catches beside ink, and what it offers for it.
@MainActor
final class PageLassoTests: XCTestCase {
    private let paper = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter)
    private let everything = [CGPoint(x: -5000, y: -5000), CGPoint(x: 5000, y: -5000), CGPoint(x: 5000, y: 5000), CGPoint(x: -5000, y: 5000)]
    private let handwriting = stroke(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 300, y: 100))
    private let square = SnappedShape.polygon([CGPoint(x: 100, y: 200), CGPoint(x: 200, y: 200), CGPoint(x: 200, y: 300), CGPoint(x: 100, y: 300)])

    private func drawn(_ ink: PKInkingTool.InkType) -> PKStroke {
        ShapeSnap.stroke(square, tool: PKInkingTool(ink, color: .black, width: 4), startingNear: .zero)
    }

    private var highlight: PKStroke {
        PKStroke(ink: PKInk(.marker, color: .yellow), path: handwriting.path)
    }

    private func item(_ content: PageItem.Content, at center: CGPoint = CGPoint(x: 300, y: 400), turned: CGFloat = 0) -> PageItem {
        PageItem(content: content, center: center, size: CGSize(width: 100, height: 60), rotation: turned)
    }

    private func unknown(_ kind: String, _ keys: [String: JSONValue] = [:]) throws -> PageItem {
        let placed: [String: JSONValue] = ["id": .uuid(UUID()), "kind": .string(kind), "x": .number(300), "y": .number(400), "w": .number(100), "h": .number(60)]
        return try XCTUnwrap(PageItem(json: .object(placed.merging(keys) { $1 })))
    }

    /// One of each kind of object this version draws.
    private var drawnObjects: [PageItem] {
        [item(.image(file: "a.png")), item(.sticker(Sticker.star.rawValue)), item(.text(TextBox(string: "Label"))),
         item(.link(PageLink(target: UUID()))), item(.tape(.rose)), item(.voice(VoiceNote(file: "a.m4a", duration: 3)))]
    }

    private func page(_ items: [PageItem]) -> NotebookPage {
        var page = paper.newPage()
        page.items = items
        return page
    }

    /// The pages one under another, as the stack lays them.
    private func frames(_ pages: [NotebookPage]) -> [UUID: CGRect] {
        Dictionary(uniqueKeysWithValues: pages.enumerated().map { ($1.id, CGRect(x: 16, y: 16 + 808 * CGFloat($0), width: 612, height: 792)) })
    }

    private func caught(_ items: [PageItem], ink: [PKStroke] = [], inside outline: [CGPoint]? = nil, picking kinds: Set<LassoKind> = .all) -> (ink: [Int], objects: Set<UUID>) {
        let page = page(items)
        let result = PageLasso.caught(inside: outline ?? everything, pages: [page], drawings: [page.id: PKDrawing(strokes: ink)], frames: frames([page]), picking: kinds)
        return (result.ink[page.id] ?? [], result.objects[page.id] ?? [])
    }

    // MARK: What is caught

    func testOneSelectionHoldsEveryKindUnderItsOwnPage() {
        let picture = item(.image(file: "a.png")), sticker = item(.sticker(Sticker.star.rawValue)), text = item(.text(TextBox(string: "Label")))
        let pages = [page([picture]), page([sticker, text]), page([])]
        let drawings = [pages[0].id: PKDrawing(strokes: [handwriting, highlight]), pages[1].id: PKDrawing(strokes: [drawn(.pen)]), pages[2].id: PKDrawing()]
        let all = PageLasso.caught(inside: everything, pages: pages, drawings: drawings, frames: frames(pages))
        XCTAssertEqual(all, LassoSelection(ink: [pages[0].id: [0, 1], pages[1].id: [0]], objects: [pages[0].id: [picture.id], pages[1].id: [sticker.id, text.id]]),
                       "and the page with nothing on it is left out")

        let second = [CGPoint(x: 0, y: 820), CGPoint(x: 640, y: 820), CGPoint(x: 640, y: 1620), CGPoint(x: 0, y: 1620)]
        let lower = PageLasso.caught(inside: second, pages: pages, drawings: drawings, frames: frames(pages))
        XCTAssertEqual(lower, LassoSelection(ink: [pages[1].id: [0]], objects: [pages[1].id: [sticker.id, text.id]]), "a loop is measured from where each page lies")
        XCTAssertTrue(PageLasso.caught(inside: [.zero, CGPoint(x: 900, y: 900)], pages: pages, drawings: drawings, frames: frames(pages)).isEmpty)
    }

    func testALockedObjectIsSkipped() {
        let open = drawnObjects, locked = drawnObjects.map { item in
            var item = item
            item.isLocked = true
            return item
        }
        XCTAssertEqual(caught(open + locked).objects, Set(open.map(\.id)))
    }

    func testAnObjectIsCaughtWithMostOfItsAreaInside() {
        for turn in [0, .pi / 6, .pi / 2, 2.5] as [CGFloat] {
            let picture = item(.image(file: "a.png"), turned: turn)
            // A loop over a part of the picture, from its left side or its top, in stack points.
            func loop(across: CGFloat, down: CGFloat) -> [CGPoint] {
                let right = across < 1 ? 100 * across : 140, foot = down < 1 ? 60 * down : 100
                return [CGPoint(x: -40, y: -40), CGPoint(x: right, y: -40), CGPoint(x: right, y: foot), CGPoint(x: -40, y: foot)]
                    .map { $0.applying(picture.placement.concatenating(CGAffineTransform(translationX: 16, y: 16))) }
            }
            for share in [0.6, 0.65, 0.9, 1] as [CGFloat] {
                XCTAssertEqual(caught([picture], inside: loop(across: share, down: 1)).objects, [picture.id], "\(share) across, turned \(turn)")
                XCTAssertEqual(caught([picture], inside: loop(across: 1, down: share)).objects, [picture.id], "\(share) down, turned \(turn)")
            }
            for share in [0.1, 0.5, 0.57] as [CGFloat] {
                XCTAssertEqual(caught([picture], inside: loop(across: share, down: 1)).objects, [], "\(share) across, turned \(turn)")
                XCTAssertEqual(caught([picture], inside: loop(across: 1, down: share)).objects, [], "\(share) down, turned \(turn)")
            }
            XCTAssertEqual(caught([picture], inside: loop(across: 0.7, down: 0.7)).objects, [], "under half of it, with its middle inside")
        }
        // Round the corners of the upright box a turned picture stands in, but not round the picture.
        let leaning = PageItem(content: .image(file: "a.png"), center: CGPoint(x: 300, y: 400), size: CGSize(width: 300, height: 20), rotation: .pi / 4)
        let corner = [CGPoint(x: 330, y: 300), CGPoint(x: 430, y: 300), CGPoint(x: 430, y: 400)]
        XCTAssertEqual(caught([leaning], inside: corner).objects, [])
    }

    func testOnlyTheChosenKindsAreCaught() {
        let objects = drawnObjects, ink = [handwriting, highlight, drawn(.pen), drawn(.marker)]
        let pictures = Set([0, 1, 4, 5].map { objects[$0].id }), texts = Set([2, 3].map { objects[$0].id })
        let expected: [LassoKind: (ink: [Int], objects: Set<UUID>)] = [
            .handwriting: ([0], []), .highlighter: ([1, 3], []), .shape: ([2], []), .picture: ([], pictures), .text: ([], texts)
        ]
        for kind in LassoKind.allCases {
            let found = caught(objects, ink: ink, picking: [kind])
            XCTAssertEqual(found.ink, expected[kind]?.ink, "\(kind)")
            XCTAssertEqual(found.objects, expected[kind]?.objects, "\(kind)")
        }
        let some = caught(objects, ink: ink, picking: [.handwriting, .shape, .text])
        XCTAssertEqual(some.ink, [0, 2])
        XCTAssertEqual(some.objects, texts)
        let none = caught(objects, ink: ink, picking: [])
        XCTAssertTrue(none.ink.isEmpty && none.objects.isEmpty)
    }

    func testWhatThisVersionDoesNotDrawIsNotCaught() throws {
        let line = JSONValue.array([.object(["id": .uuid(UUID()), "length": .number(90)])])
        let table = try unknown("table", ["columns": line, "rows": line, "cells": .array([])])
        let writing = try unknown("ink", ["ink": .string("object.pkdrawing"), "inkSize": .object(["width": .number(100), "height": .number(60)])])
        let objects = [table, writing, try unknown("hologram"), item(.sticker("a sticker of a newer version"))]
        XCTAssertEqual(caught(objects).objects, [])
    }

    // MARK: What is offered

    func testASelectionWithAnObjectOffersWhatSuitsEveryPart() {
        let page = UUID(), other = UUID()
        for selection in [LassoSelection(objects: [page: [UUID()]]), LassoSelection(ink: [page: [0]], objects: [page: [UUID()]]),
                          LassoSelection(ink: [page: [0, 1]], objects: [page: [], other: [UUID()]])] {
            XCTAssertEqual(LassoAction.offered(for: selection), [.move, .resize, .rotate, .cut, .copy, .duplicate, .delete])
            XCTAssertEqual(LassoAction.offered(for: selection, isReadOnly: true), [.copy])
        }
    }

    func testInkAloneOffersAllItDoesToday() {
        let ink = LassoSelection(ink: [UUID(): [0, 2]], objects: [UUID(): []])
        XCTAssertEqual(LassoAction.offered(for: ink), Set(LassoAction.allCases))
        XCTAssertEqual(LassoAction.offered(for: ink, isReadOnly: true), [.cut, .copy, .duplicate, .delete, .turnIntoText, .makeFlashcard])
        for empty in [LassoSelection(), LassoSelection(ink: [UUID(): []], objects: [UUID(): []])] {
            XCTAssertTrue(empty.isEmpty)
            XCTAssertEqual(LassoAction.offered(for: empty), [])
            XCTAssertEqual(LassoAction.offered(for: empty, isReadOnly: true), [])
        }
    }

    // MARK: The tray's lasso

    func testTheTraysLassoStillCatchesInkOnly() async throws {
        let flow = UserDefaults.standard.object(forKey: SettingsKey.pageFlow)
        UserDefaults.standard.set(PageFlow.continuous.rawValue, forKey: SettingsKey.pageFlow)
        addTeardownBlock { UserDefaults.standard.set(flow, forKey: SettingsKey.pageFlow) }
        let root = temporaryRoot(self)
        let manifest = NotebookManifest(title: "Notes", defaults: paper, pages: [page([item(.sticker(Sticker.star.rawValue)), item(.image(file: "a.png"))])])
        let id = manifest.pages[0].id, package = NotebookPackage(root: root, id: manifest.id)
        try await package.create(manifest)
        _ = try await package.write(SaveSnapshot(manifest: manifest, ink: [id: PKDrawing(strokes: [handwriting, highlight, drawn(.pen)])]))
        let session = EditorSession(document: try await NotebookDocument.open(manifest.id, root: root)), document = session.document
        let toolbox = Toolbox(defaults: nil)
        let controller = PageStackController(session: session, toolbox: toolbox)
        session.canvas = controller
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 834, height: 1194)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in window.isHidden = true }
        controller.view.layoutIfNeeded()
        await waitUntil { controller.canvas(forPage: 0)?.isLoaded == true }

        let objects = document.pages[0].items
        XCTAssertEqual(objects.count, 2)
        toolbox.take(.lasso)
        controller.catchInk(inside: everything)
        XCTAssertEqual(session.inkSelectionCount, 3)
        controller.deleteInkSelection()
        XCTAssertEqual(document.loadedInk(id)?.strokes.count, 0)
        XCTAssertEqual(document.pages[0].items, objects, "what the lasso can't show as caught stays as it was")
    }
}
