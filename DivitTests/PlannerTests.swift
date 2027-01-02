import XCTest
import PDFKit
import PencilKit
@testable import Divit

/// Planners: the pages a period calls for, their links, dates and layout, and what moving, copying, saving and exporting keep.
@MainActor
final class PlannerTests: XCTestCase {
    private let britain = Locale(identifier: "en_GB"), america = Locale(identifier: "en_US")

    private func march(_ kinds: Set<PlannerPageKind> = Set(PlannerPageKind.allCases), locale: Locale? = nil, weekStart: Locale.Weekday? = nil,
                       dateFormat: PlannerDateFormat = .region) throws -> Planner {
        try Planner(from: "2027-03-01", through: "2027-03-31", kinds: kinds, locale: locale ?? britain, weekStart: weekStart, dateFormat: dateFormat)
    }

    private func open(_ manifest: NotebookManifest) async throws -> NotebookDocument {
        let root = temporaryRoot(self)
        try await NotebookPackage(root: root, id: manifest.id).create(manifest)
        return try await NotebookDocument.open(manifest.id, root: root)
    }

    private func days(_ kind: PlannerPageKind, in pages: [NotebookPage]) -> [String] {
        pages.compactMap(\.plannerEntry).filter { $0.kind == kind }.map(\.day)
    }

    private func page(_ kind: PlannerPageKind, _ day: String, in pages: [NotebookPage]) throws -> NotebookPage {
        try XCTUnwrap(pages.first { $0.plannerEntry == PlannerEntry(kind: kind, day: day) }, "\(kind) \(day)")
    }

    private func targets(_ page: NotebookPage) -> [UUID] { page.items.compactMap { $0.link?.target } }

    /// What each link on a page opens, as "week 2027-03-01", sorted. A link to a page that isn't there is "missing".
    private func opened(from page: NotebookPage, in pages: [NotebookPage]) -> [String] {
        targets(page).map { target in
            pages.first { $0.id == target }?.plannerEntry.map { "\($0.kind.rawValue) \($0.day)" } ?? "missing"
        }.sorted()
    }

    private func marchDays(_ range: ClosedRange<Int>) -> [String] { range.map { String(format: "day 2027-03-%02ld", $0) } }

    private func assertRefused(_ expected: PlannerError, _ first: String, _ last: String, kinds: Set<PlannerPageKind> = [.day], line: UInt = #line) {
        XCTAssertThrowsError(try Planner(from: first, through: last, kinds: kinds, locale: britain), line: line) {
            XCTAssertEqual($0 as? PlannerError, expected, line: line)
        }
    }

    // MARK: Pages

    func testAYearHasEveryPageInOrder() throws {
        let pages = try Planner(from: "2027-01-01", through: "2027-12-31", locale: britain).notebook(title: "2027").pages
        let counts: [(PlannerPageKind, Int)] = [(.year, 1), (.month, 12), (.week, 53), (.day, 365)]
        let expected = counts.flatMap { kind, count in Array(repeating: kind, count: count) }
        XCTAssertEqual(pages.map { $0.plannerEntry?.kind }, expected)
        XCTAssertEqual(days(.year, in: pages), ["2027-01-01"])
        XCTAssertEqual(days(.month, in: pages), (1...12).map { String(format: "2027-%02ld-01", $0) })
        let weeks = days(.week, in: pages), each = days(.day, in: pages)
        XCTAssertEqual(weeks.first, "2026-12-28", "the first week begins before the period")
        XCTAssertEqual(weeks.last, "2027-12-27")
        XCTAssertEqual(weeks, weeks.sorted())
        XCTAssertEqual(each.first, "2027-01-01")
        XCTAssertEqual(each.last, "2027-12-31")
        XCTAssertEqual(each, each.sorted())
        XCTAssertEqual(Set(each).count, 365)
        XCTAssertTrue(pages.allSatisfy { $0.day == nil }, "no page is taken for a journal's")
        XCTAssertTrue(pages.allSatisfy { $0.plannerEntry?.isCopy == false })
    }

    func testOnlyTheChosenTypesAreMadeAndLinked() throws {
        let pages = try march([.month, .day]).notebook(title: "March").pages
        XCTAssertEqual(pages.count, 32)
        XCTAssertEqual(days(.month, in: pages), ["2027-03-01"])
        XCTAssertEqual(days(.day, in: pages).count, 31)
        let ids = Set(pages.map(\.id))
        for page in pages {
            XCTAssertFalse(targets(page).isEmpty)
            XCTAssertTrue(ids.isSuperset(of: targets(page)), "every link opens a page of the planner")
        }
    }

    func testABadPeriodIsRefused() {
        assertRefused(.endsBeforeItStarts, "2027-03-02", "2027-03-01")
        assertRefused(.badDate("2027-02-30"), "2027-02-30", "2027-03-01")
        assertRefused(.badDate("2027-02-29"), "2027-02-01", "2027-02-29")
        assertRefused(.badDate("2027-3-1"), "2027-3-1", "2027-03-31")
        assertRefused(.badDate(""), "", "2027-03-31")
        assertRefused(.noPageKinds, "2027-03-01", "2027-03-31", kinds: [])
        XCTAssertNoThrow(try Planner(from: "2028-02-29", through: "2028-02-29", locale: britain), "one day is a period, and 2028 is a leap year")
    }

    // MARK: Links

    func testPagesLinkToEachOther() throws {
        let pages = try march().notebook(title: "March").pages
        let weeks = ["2027-03-01", "2027-03-08", "2027-03-15", "2027-03-22", "2027-03-29"]
        XCTAssertEqual(days(.week, in: pages), weeks)
        XCTAssertEqual(opened(from: try page(.year, "2027-01-01", in: pages), in: pages), ["month 2027-03-01"])
        XCTAssertEqual(opened(from: try page(.month, "2027-03-01", in: pages), in: pages),
                       marchDays(1...31) + weeks.map { "week \($0)" } + ["year 2027-01-01"])
        for (index, week) in weeks.enumerated() {
            let first = 1 + index * 7
            XCTAssertEqual(opened(from: try page(.week, week, in: pages), in: pages),
                           marchDays(first...min(first + 6, 31)) + ["month 2027-03-01", "year 2027-01-01"], week)
        }
        for (index, day) in days(.day, in: pages).enumerated() {
            XCTAssertEqual(opened(from: try page(.day, day, in: pages), in: pages),
                           ["month 2027-03-01", "week \(weeks[index / 7])", "year 2027-01-01"], day)
        }
    }

    func testAWeekLinksToBothItsMonthsAndYears() throws {
        let pages = try Planner(from: "2026-12-01", through: "2027-01-31", locale: britain).notebook(title: "Winter").pages
        let links = opened(from: try page(.week, "2026-12-28", in: pages), in: pages)
        XCTAssertEqual(links.filter { !$0.hasPrefix("day") }, ["month 2026-12-01", "month 2027-01-01", "year 2026-01-01", "year 2027-01-01"])
        XCTAssertEqual(links.count, 11)
    }

    func testDatesWithoutAPageAreText() throws {
        let planner = try march([.week]), pages = planner.notebook(title: "Weeks").pages
        XCTAssertEqual(pages.count, 5)
        for page in pages {
            let entry = try XCTUnwrap(page.plannerEntry)
            let week = planner.days(.day, from: entry.day, through: planner.lastDay(of: .week, with: entry.day))
            XCTAssertEqual(week.count, 7)
            let boxes = page.items.compactMap(\.text?.string)
            for day in week { XCTAssertTrue(boxes.contains { $0.hasSuffix(", " + planner.dateText(day)) }, "\(day) in \(boxes)") }
            XCTAssertTrue(targets(page).isEmpty)
        }
    }

    // MARK: Layout

    func testLinksFitTheirPageAndNeverOverlap() throws {
        for size in PageSize.allCases {
            // August 2027 touches six weeks, and the week of 28 December two years.
            let pages = try Planner(from: "2026-12-01", through: "2027-08-31", locale: britain, pageSize: size).notebook(title: "Plan").pages
            for page in pages {
                let entry = try XCTUnwrap(page.plannerEntry), name = "\(size) \(entry.kind) \(entry.day)"
                XCTAssertEqual(page.size, size.points)
                let bounds = CGRect(origin: .zero, size: page.size), items = page.items
                XCTAssertTrue(items.allSatisfy { bounds.contains($0.boundingBox) }, name)
                let links = items.filter { $0.link != nil }.map(\.boundingBox)
                for (index, link) in links.enumerated() {
                    XCTAssertFalse(links[(index + 1)...].contains { $0.intersects(link) }, name)
                }
            }
        }
    }

    func testADateKeepsItsPlaceWhateverThePeriod() throws {
        func centers(_ planner: Planner) throws -> [CGPoint] {
            try page(.month, "2027-03-01", in: planner.notebook(title: "Plan").pages).items.map(\.center)
        }
        let whole = try centers(march())
        let week = try centers(Planner(from: "2027-03-10", through: "2027-03-12", locale: britain))
        XCTAssertEqual(whole.count, week.count)
        for (a, b) in zip(whole, week) {
            XCTAssertEqual(a.x, b.x, accuracy: 0.01)
            XCTAssertEqual(a.y, b.y, accuracy: 0.01)
        }
    }

    // MARK: Region

    func testWeeksStartAsTheRegionDoes() throws {
        let sunday = try march(locale: america), monday = try march(locale: britain)
        XCTAssertEqual(sunday.weekStart, .sunday)
        XCTAssertEqual(monday.weekStart, .monday)
        XCTAssertEqual(days(.week, in: sunday.notebook(title: "US").pages), ["2027-02-28", "2027-03-07", "2027-03-14", "2027-03-21", "2027-03-28"])
        XCTAssertEqual(days(.week, in: monday.notebook(title: "UK").pages), ["2027-03-01", "2027-03-08", "2027-03-15", "2027-03-22", "2027-03-29"])
    }

    func testTheWeekStartCanBeSet() throws {
        let planner = try march(locale: america, weekStart: .monday)
        XCTAssertEqual(days(.week, in: planner.notebook(title: "US").pages).first, "2027-03-01")
        let saturday = try march(locale: america, weekStart: .saturday)
        XCTAssertEqual(days(.week, in: saturday.notebook(title: "US").pages).first, "2027-02-27")
    }

    func testTitlesFollowTheDateFormat() throws {
        func title(_ locale: Locale, _ format: PlannerDateFormat) throws -> String {
            let pages = try march(locale: locale, dateFormat: format).notebook(title: "March").pages
            return try XCTUnwrap(page(.day, "2027-03-01", in: pages).items.first?.text?.string)
        }
        let cases: [(Locale, PlannerDateFormat, String)] = [
            (america, .region, "March 1, 2027"), (britain, .region, "1 March 2027"), (britain, .yearMonthDay, "2027-03-01"),
            (america, .dayMonthYear, "1 March 2027"), (britain, .monthDayYear, "March 1, 2027"),
        ]
        for (locale, format, expected) in cases {
            let written = try title(locale, format)
            XCTAssertTrue(written.contains(expected), "\(written) for \(locale.identifier) \(format)")
        }
    }

    // MARK: Kept in a notebook

    func testAPlannerIsTheSameWhenItIsOpenedAgain() async throws {
        let planner = try Planner(from: "2027-03-01", through: "2027-03-14", kinds: [.month, .week, .day], locale: america, weekStart: .monday,
                                  dateFormat: .dayMonthYear, paperColor: .sage, pageSize: .a5)
        let manifest = planner.notebook(title: "March")
        XCTAssertEqual(manifest.planner, planner)
        XCTAssertEqual(manifest.schemaVersion, NotebookManifest.currentSchemaVersion)
        let document = try await open(manifest)
        XCTAssertEqual(document.manifest.planner, planner)
        XCTAssertEqual(document.pages.map(\.id), manifest.pages.map(\.id))
        XCTAssertEqual(document.pages.map(\.plannerEntry), manifest.pages.map(\.plannerEntry))
        XCTAssertEqual(document.pages.map { $0.items.compactMap(\.link) }, manifest.pages.map { $0.items.compactMap(\.link) })
    }

    func testLinksHoldWhenPagesMove() async throws {
        let document = try await open(march().notebook(title: "March"))
        var before: [UUID: [String]] = [:]
        for page in document.pages { before[page.id] = opened(from: page, in: document.pages) }
        document.movePage(from: 0, to: 20)
        document.movePage(from: 30, to: 2)
        let blank = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter).newPage()
        document.insertPages([blank], at: 0)
        XCTAssertEqual(document.pages.first?.id, blank.id)
        XCTAssertEqual(document.pages.count, before.count + 1)
        for page in document.pages.dropFirst() { XCTAssertEqual(opened(from: page, in: document.pages), before[page.id]) }
    }

    func testACopiedDayKeepsItsLinks() async throws {
        let document = try await open(march().notebook(title: "March"))
        let original = try page(.day, "2027-03-10", in: document.pages)
        let index = try XCTUnwrap(document.index(of: original.id))
        let place = await document.duplicatePage(at: index)
        let copy = document.pages[try XCTUnwrap(place)]
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertEqual(copy.plannerEntry, PlannerEntry(kind: .day, day: "2027-03-10", isCopy: true))
        XCTAssertEqual(targets(copy), targets(original))
        XCTAssertEqual(opened(from: copy, in: document.pages), ["month 2027-03-01", "week 2027-03-08", "year 2027-01-01"])
        XCTAssertEqual(document.pages[index].plannerEntry?.isCopy, false)

        let blank = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter).newPage()
        XCTAssertNil(blank.duplicated().plannerEntry, "a copy of any other page isn't made a planner page")
    }

    func testAnExportedPlannerKeepsItsLinks() async throws {
        let document = try await open(Planner(from: "2027-03-01", through: "2027-03-10", locale: britain).notebook(title: "March"))
        document.movePage(from: 0, to: document.pages.count - 1)
        document.movePage(from: 5, to: 1)
        let pages = document.pages
        let url = try await NotebookExporter.export(.init(title: "March", pages: pages, inMemoryInk: [:], package: document.package)) { _ in }
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(pdf.pageCount, pages.count)
        for (index, page) in pages.enumerated() {
            let annotations = try XCTUnwrap(pdf.page(at: index)).annotations.filter { $0.type == "Link" }
            let links = page.items.filter { $0.link != nil }
            XCTAssertEqual(annotations.count, links.count, "page \(index + 1)")
            for link in links {
                let spot = CGPoint(x: link.center.x, y: page.size.height - link.center.y)
                let annotation = try XCTUnwrap(annotations.first { $0.bounds.contains(spot) }, "page \(index + 1)")
                let destination = (annotation.action as? PDFActionGoTo)?.destination ?? annotation.destination
                XCTAssertEqual(destination?.page.map(pdf.index(for:)), pages.firstIndex { $0.id == link.link?.target }, "page \(index + 1)")
            }
        }
    }
}
