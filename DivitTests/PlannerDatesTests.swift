import XCTest
import PencilKit
@testable import Divit

/// Dates added to a planner in use: the pages and links that come, where they go, and everything that stays as it was.
@MainActor
final class PlannerDatesTests: XCTestCase {
    private func planner(through lastDay: String = "2027-03-31", weekStart: Locale.Weekday? = nil) throws -> Planner {
        try Planner(from: "2027-03-01", through: lastDay, locale: Locale(identifier: "en_GB"), weekStart: weekStart)
    }

    private func open(_ manifest: NotebookManifest, root: StorageRoot? = nil) async throws -> NotebookDocument {
        let root = root ?? temporaryRoot(self)
        try await NotebookPackage(root: root, id: manifest.id).create(manifest)
        return try await NotebookDocument.open(manifest.id, root: root)
    }

    private func page(_ kind: PlannerPageKind, _ day: String, in document: NotebookDocument) throws -> NotebookPage {
        try XCTUnwrap(document.pages.first { $0.plannerEntry == PlannerEntry(kind: kind, day: day) }, "\(kind) \(day)")
    }

    private func names(_ pages: [NotebookPage]) -> [String] {
        pages.map { page in page.plannerEntry.map { "\($0.kind.rawValue) \($0.day)" } ?? "other" }
    }

    private func targets(_ page: NotebookPage) -> [UUID] { page.items.compactMap { $0.link?.target } }

    /// What each link on a page opens, as "week 2027-03-01", sorted. A link to a page that isn't there is "missing".
    private func opened(from page: NotebookPage, in document: NotebookDocument) -> [String] {
        targets(page).map { target in document.pages.first { $0.id == target }.map { names([$0])[0] } ?? "missing" }.sorted()
    }

    private func days(_ month: String, _ range: ClosedRange<Int>) -> [String] { range.map { "day \(month)-" + String(format: "%02ld", $0) } }

    private func step(_ document: NotebookDocument, _ change: () throws -> Void) rethrows {
        document.undoManager.beginUndoGrouping()
        defer { document.undoManager.endUndoGrouping() }
        try change()
    }

    // MARK: What is added

    func testAddingAMonthAddsItsPagesAndLinks() async throws {
        let document = try await open(planner().notebook(title: "Spring"))
        let before = Set(document.pages.map(\.id))
        let year = try page(.year, "2027-01-01", in: document), week = try page(.week, "2027-03-29", in: document)
        let march = try page(.month, "2027-03-01", in: document)

        let added = try document.addPlannerDates(from: "2027-04-01", through: "2027-04-30")

        let new = document.pages.filter { !before.contains($0.id) }
        XCTAssertEqual(added, new.map(\.id))
        let firsts = ["month 2027-04-01", "week 2027-04-05", "week 2027-04-12", "week 2027-04-19", "week 2027-04-26"]
        XCTAssertEqual(names(new), firsts + days("2027-04", 1...30))
        XCTAssertEqual(document.pages.count, before.count + 35)
        XCTAssertEqual(document.manifest.planner, try Planner(from: "2027-03-01", through: "2027-04-30", locale: Locale(identifier: "en_GB")))
        for page in new {
            XCTAssertTrue(targets(page).contains(year.id))
            XCTAssertFalse(opened(from: page, in: document).contains("missing"))
        }
        XCTAssertEqual(opened(from: try page(.day, "2027-04-01", in: document), in: document),
                       ["month 2027-04-01", "week 2027-03-29", "year 2027-01-01"])
        XCTAssertEqual(opened(from: try page(.year, "2027-01-01", in: document), in: document), ["month 2027-03-01", "month 2027-04-01"])
        XCTAssertEqual(opened(from: try page(.week, "2027-03-29", in: document), in: document),
                       days("2027-03", 29...31) + days("2027-04", 1...4) + ["month 2027-03-01", "month 2027-04-01", "year 2027-01-01"])
        XCTAssertEqual(try page(.year, "2027-01-01", in: document).id, year.id)
        XCTAssertEqual(try page(.week, "2027-03-29", in: document).id, week.id)
        XCTAssertEqual(try page(.month, "2027-03-01", in: document), march, "nothing new belongs on March")
    }

    func testEarlierDatesAndTheDaysBetweenAreAddedInOrder() async throws {
        let document = try await open(planner().notebook(title: "Spring"))
        try document.addPlannerDates(from: "2027-02-01", through: "2027-02-03")
        try document.addPlannerDates(from: "2027-05-01", through: "2027-05-02")
        let whole = try Planner(from: "2027-02-01", through: "2027-05-02", locale: Locale(identifier: "en_GB"))
        XCTAssertEqual(document.manifest.planner, whole)
        XCTAssertEqual(names(document.pages), names(whole.notebook(title: "Whole").pages))
    }

    func testDatesItAlreadyHasAddNothing() async throws {
        let document = try await open(planner().notebook(title: "March"))
        let before = document.manifest
        XCTAssertEqual(try document.addPlannerDates(from: "2027-03-05", through: "2027-03-20"), [])
        XCTAssertEqual(document.manifest, before)
        XCTAssertFalse(document.undoManager.canUndo)
    }

    // MARK: What stays

    func testPagesInUseKeepEverythingOnThem() async throws {
        let root = temporaryRoot(self)
        let document = try await open(planner().notebook(title: "March"), root: root)
        let week = try page(.week, "2027-03-29", in: document).id, removed = try page(.day, "2027-03-31", in: document).id
        _ = await document.ink(week)
        document.canvasDidChangeInk(week, to: PKDrawing(strokes: [dot(at: CGPoint(x: 100, y: 300)), dot(at: CGPoint(x: 140, y: 300))]))
        let note = PageItem(content: .text(TextBox(string: "Dentist")), center: CGPoint(x: 200, y: 400), size: CGSize(width: 120, height: 30))
        document.updateItems(onPage: week, actionName: "Edit") { items in
            items.removeAll { $0.link?.target == removed }
            items.append(note)
        }
        document.setTags([week: ["Work"]])
        let saved = await document.flush()
        XCTAssertTrue(saved)
        let before = document.pages
        XCTAssertNotNil(before.first { $0.id == week }?.inkHash)

        try document.addPlannerDates(from: "2027-04-01", through: "2027-04-30")

        for old in before {
            var now = try XCTUnwrap(document.pages.first { $0.id == old.id })
            XCTAssertEqual(Array(now.items.prefix(old.items.count)), old.items)
            XCTAssertTrue(now.items.dropFirst(old.items.count).allSatisfy { $0.link != nil })
            now.items = old.items
            XCTAssertEqual(now, old, "only links are added")
        }
        let now = try page(.week, "2027-03-29", in: document)
        XCTAssertEqual(now.tags, ["Work"])
        XCTAssertTrue(now.items.contains { $0.id == note.id })
        XCTAssertFalse(targets(now).contains(removed), "a removed link stays removed")
        XCTAssertTrue(opened(from: now, in: document).contains("day 2027-04-01"))

        let savedAgain = await document.flush()
        XCTAssertTrue(savedAgain)
        let reopened = try await NotebookDocument.open(document.id, root: root)
        let ink = await reopened.ink(week)
        XCTAssertEqual(ink.strokes.count, 2)
        XCTAssertEqual(reopened.pages.map(\.id), document.pages.map(\.id))
    }

    func testOneUndoTakesTheDatesBackAndRedoBringsThemAgain() async throws {
        let root = temporaryRoot(self)
        let document = try await open(planner().notebook(title: "March"), root: root)
        document.undoManager.groupsByEvent = false
        let period = document.manifest.planner, week = try page(.week, "2027-03-29", in: document).id
        _ = await document.ink(week)
        step(document) { document.canvasDidChangeInk(week, to: PKDrawing(strokes: [dot(at: CGPoint(x: 100, y: 300))])) }
        var before = document.pages
        try step(document) { try document.addPlannerDates(from: "2027-04-01", through: "2027-04-30") }
        let grown = document.manifest.planner

        // The save gives the week's page its ink's hash, which Undo must not take back.
        let saved = await document.flush()
        XCTAssertTrue(saved)
        let after = document.pages
        let hash = try XCTUnwrap(document.pages.first { $0.id == week }?.inkHash)
        let weekIndex = try XCTUnwrap(before.firstIndex { $0.id == week })
        XCTAssertNotEqual(before[weekIndex].inkHash, hash)
        before[weekIndex].inkHash = hash

        document.undoManager.undo()
        XCTAssertEqual(document.pages, before)
        XCTAssertEqual(document.manifest.planner, period)
        XCTAssertEqual(document.loadedInk(week)?.strokes.count, 1)
        let savedUndone = await document.flush()
        XCTAssertTrue(savedUndone)
        let reopened = try await NotebookDocument.open(document.id, root: root)
        let ink = await reopened.ink(week)
        XCTAssertEqual(ink.strokes.count, 1)
        XCTAssertEqual(reopened.pages.count, before.count)

        document.undoManager.redo()
        XCTAssertEqual(document.pages, after)
        XCTAssertEqual(document.manifest.planner, grown)
        document.undoManager.undo()
        XCTAssertEqual(document.pages, before, "and once more")
    }

    func testNewPagesLinkToTheOriginalNotACopy() async throws {
        let document = try await open(planner(through: "2027-03-10").notebook(title: "March"))
        let original = try page(.month, "2027-03-01", in: document).id
        let place = await document.duplicatePage(at: try XCTUnwrap(document.index(of: original)))
        document.movePage(from: try XCTUnwrap(place), to: 0)
        let copy = document.pages[0]
        XCTAssertEqual(copy.plannerEntry?.isCopy, true)

        let added = try document.addPlannerDates(from: "2027-03-11", through: "2027-03-20")

        XCTAssertEqual(document.pages[0], copy)
        for day in 11...20 {
            let new = try page(.day, "2027-03-\(day)", in: document)
            XCTAssertTrue(targets(new).contains(original))
            XCTAssertFalse(targets(new).contains(copy.id))
        }
        let links = Set(targets(try page(.month, "2027-03-01", in: document)))
        XCTAssertTrue(links.isSuperset(of: added), "the original gains the new days and week")
    }

    func testADeletedPageDoesNotComeBack() async throws {
        let document = try await open(planner().notebook(title: "March"))
        let day = try page(.day, "2027-03-10", in: document).id, week = try page(.week, "2027-03-29", in: document).id
        document.removePages([day, week])
        let added = try document.addPlannerDates(from: "2027-04-01", through: "2027-04-30")
        XCTAssertEqual(added.count, 35)
        XCTAssertFalse(names(document.pages).contains("day 2027-03-10"))
        XCTAssertFalse(names(document.pages).contains("week 2027-03-29"))
        for page in document.pages where added.contains(page.id) {
            XCTAssertFalse(opened(from: page, in: document).contains("missing"))
        }
        XCTAssertEqual(opened(from: try page(.day, "2027-04-01", in: document), in: document), ["month 2027-04-01", "year 2027-01-01"])
    }

    // MARK: Where they go

    func testNewDaysFollowTheDaysWhereverTheyAre() async throws {
        let document = try await open(planner().notebook(title: "March"))
        XCTAssertTrue(document.movePages(document.pages.filter { $0.plannerEntry?.kind == .day }.map(\.id), toSlot: 0))
        try document.addPlannerDates(from: "2027-04-01", through: "2027-04-30")
        let order = names(document.pages)
        XCTAssertEqual(Array(order.prefix(61)), days("2027-03", 1...31) + days("2027-04", 1...30))
        XCTAssertEqual(order.dropFirst(61).first, "year 2027-01-01")
    }

    func testATypeWithNoPageLeftGoesBeforeTheNext() async throws {
        let document = try await open(planner().notebook(title: "March"))
        document.removePages(document.pages.filter { [.month, .day].contains($0.plannerEntry?.kind) }.map(\.id))
        try document.addPlannerDates(from: "2027-04-01", through: "2027-04-02")
        XCTAssertEqual(names(document.pages), ["year 2027-01-01", "month 2027-04-01", "week 2027-03-01", "week 2027-03-08", "week 2027-03-15",
                                               "week 2027-03-22", "week 2027-03-29", "day 2027-04-01", "day 2027-04-02"])
    }

    func testNewWeeksKeepThePlannersOwnStart() async throws {
        let start: Locale.Weekday = Locale.current.firstDayOfWeek == .wednesday ? .thursday : .wednesday
        let document = try await open(planner(weekStart: start).notebook(title: "March"))
        try document.addPlannerDates(from: "2027-04-01", through: "2027-04-30")
        XCTAssertEqual(document.manifest.planner?.weekStart, start)
        let weeks = document.pages.compactMap(\.plannerEntry).filter { $0.kind == .week }.map(\.day)
        let expected: [String] = start == .wednesday
            ? ["2027-02-24", "2027-03-03", "2027-03-10", "2027-03-17", "2027-03-24", "2027-03-31", "2027-04-07", "2027-04-14", "2027-04-21", "2027-04-28"]
            : ["2027-02-25", "2027-03-04", "2027-03-11", "2027-03-18", "2027-03-25", "2027-04-01", "2027-04-08", "2027-04-15", "2027-04-22", "2027-04-29"]
        XCTAssertEqual(weeks, expected)
    }

    // MARK: Refused

    func testAReadOnlyPlannerIsLeftAlone() async throws {
        let root = temporaryRoot(self)
        var manifest = try planner().notebook(title: "Future")
        manifest.schemaVersion = 99
        let package = NotebookPackage(root: root, id: manifest.id)
        try FileManager.default.createDirectory(at: package.url, withIntermediateDirectories: true)
        try ManifestCodec.encode(manifest).write(to: package.manifestURL)
        let document = try await NotebookDocument.open(manifest.id, root: root)
        XCTAssertTrue(document.isReadOnly)
        let before = document.manifest
        XCTAssertEqual(try document.addPlannerDates(from: "2027-04-01", through: "2027-04-30"), [])
        XCTAssertEqual(document.manifest, before)
    }

    func testOnlyAPlannerAndARealPeriodAreTaken() async throws {
        func assertRefused(_ expected: PlannerError, _ document: NotebookDocument, _ first: String, _ last: String, line: UInt = #line) {
            let before = document.manifest
            XCTAssertThrowsError(try document.addPlannerDates(from: first, through: last), line: line) {
                XCTAssertEqual($0 as? PlannerError, expected, line: line)
            }
            XCTAssertEqual(document.manifest, before, line: line)
            XCTAssertFalse(document.undoManager.canUndo, line: line)
        }
        let defaults = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter)
        let notes = try await open(NotebookManifest(title: "Notes", defaults: defaults, pages: [defaults.newPage()]))
        assertRefused(.notAPlanner, notes, "2027-04-01", "2027-04-30")
        let march = try await open(planner().notebook(title: "March"))
        assertRefused(.badDate("2027-04-31"), march, "2027-04-01", "2027-04-31")
        assertRefused(.endsBeforeItStarts, march, "2027-04-30", "2027-04-01")
    }
}
