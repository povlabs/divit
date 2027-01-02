import Foundation
import CoreGraphics

/// Where a page of a planner shows a date. It depends on the page alone, never on the planner's period, so a date that
/// gets its page later is linked from the place it was printed at.
struct PlannerPlace: Sendable {
    /// The page the date opens, when the planner has it.
    var entry: PlannerEntry
    var label: String
    var frame: CGRect
}

extension Planner {
    /// A new notebook with all the planner's pages, linked. Save it with `NotebookPackage.create(_:)`.
    func notebook(title: String) -> NotebookManifest {
        let entries = entries
        let pageIDs = Dictionary(entries.map { ($0, UUID()) }, uniquingKeysWith: { first, _ in first })
        var manifest = NotebookManifest(title: title, defaults: PageDefaults(template: .dotted, paperColor: paperColor, pageSize: pageSize),
                                        pages: entries.map { page(for: $0, linking: pageIDs) })
        manifest.planner = self
        return manifest
    }

    /// Every page the period calls for: years, months, weeks, then days, each by date. The first week can begin before the period.
    var entries: [PlannerEntry] {
        PlannerPageKind.allCases.filter(kinds.contains).flatMap { kind in
            days(kind, from: firstDay, through: lastDay).map { PlannerEntry(kind: kind, day: $0) }
        }
    }

    /// The page for `entry`, with links to the pages in `pageIDs` and its other dates as text.
    func page(for entry: PlannerEntry, linking pageIDs: [PlannerEntry: UUID]) -> NotebookPage {
        // Week Planner paper names its days in the iPad's region and order, which may not be the planner's.
        var page = NotebookPage.template(entry.kind == .day ? .dayPlanner : .dotted, color: paperColor, size: pageSize)
        if let id = pageIDs[entry] { page.id = id }
        page.plannerEntry = entry
        let heading = textItem(title(of: entry), fontSize: 26 * unit, isBold: true, in: frame(x: Self.left, y: 10, width: Self.width, height: 36))
        let dates = places(on: entry).map { place in
            if let pageID = pageIDs[place.entry] { return linkItem(place, to: pageID) }
            return textItem(place.label, fontSize: place.frame.height * 14 / 30, in: place.frame)
        }
        page.items = [heading] + (entry.kind == .month ? weekdayHeadings(entry.day) : []) + dates
        return page
    }

    private func title(of entry: PlannerEntry) -> String {
        switch entry.kind {
        case .year: yearText(entry.day)
        case .month: monthText(entry.day)
        case .week: "\(dateText(entry.day)) – \(dateText(lastDay(of: .week, with: entry.day)))"
        case .day: "\(weekdayName(entry.day, .wide)), \(dateText(entry.day))"
        }
    }

    // MARK: Items

    func linkItem(_ place: PlannerPlace, to pageID: UUID) -> PageItem {
        PageItem(content: .link(PageLink(target: pageID, label: place.label)), center: CGPoint(x: place.frame.midX, y: place.frame.midY), size: place.frame.size)
    }

    /// One line, set smaller where it would run past its frame.
    private func textItem(_ string: String, fontSize: CGFloat, isBold: Bool = false, in frame: CGRect) -> PageItem {
        let smallest = TextBox.fontSizes.lowerBound
        var box = TextBox(string: string, fontSize: max(fontSize, smallest), isBold: isBold)
        let natural = box.naturalWidth(limit: 10_000)
        // Small type is spaced a little wider, so it is shrunk a little further than its width alone asks.
        if natural > frame.width { box.fontSize = max(box.fontSize * frame.width / natural * 0.95, smallest) }
        return PageItem(content: .text(box), center: CGPoint(x: frame.midX, y: frame.midY),
                        size: CGSize(width: frame.width, height: box.height(width: frame.width)))
    }

    // MARK: Layout, in units of an 800-wide page as paper is ruled

    private static let left: CGFloat = 32
    private static let width: CGFloat = 736
    private static let gap: CGFloat = 12
    /// Below the title and the row of links under it. Day Planner paper begins at 100.
    private static let bodyTop: CGFloat = 120
    private static let weekdayHeight: CGFloat = 28
    /// A month's row is the week, two columns wide, then its seven days.
    private static let monthColumn = width / 9
    private static let monthGap: CGFloat = 6

    private var unit: CGFloat { pageSize.points.width / 800 }
    private var bodyBottom: CGFloat { pageSize.points.height / unit - 40 }
    private var isWide: Bool { pageSize.points.width > pageSize.points.height }

    private func frame(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: x * unit, y: y * unit, width: width * unit, height: height * unit)
    }

    /// Every date `entry`'s page shows that can have a page of its own.
    func places(on entry: PlannerEntry) -> [PlannerPlace] {
        let first = entry.day, last = lastDay(of: entry.kind, with: first)
        func all(_ kind: PlannerPageKind) -> [String] { days(kind, from: first, through: last) }
        func place(_ kind: PlannerPageKind, _ day: String, _ label: String, _ frame: CGRect) -> PlannerPlace {
            PlannerPlace(entry: PlannerEntry(kind: kind, day: day), label: label, frame: frame)
        }
        /// In the row under the title.
        func above(_ kind: PlannerPageKind, _ day: String, _ label: String, x: CGFloat, width: CGFloat) -> PlannerPlace {
            place(kind, day, label, frame(x: x, y: 54, width: width, height: 36))
        }

        switch entry.kind {
        case .year:
            return all(.month).enumerated().map { index, month in
                place(.month, month, monthName(month), cellHead(index, columns: isWide ? 4 : 3, rows: isWide ? 3 : 4))
            }
        case .month:
            let years = all(.year).map { above(.year, $0, yearText($0), x: Self.left, width: 160) }
            var grid: [PlannerPlace] = []
            for (row, week) in all(.week).enumerated() {
                grid.append(place(.week, week, shortWeekText(week), monthFrame(row: row, column: 0, span: 2)))
                for (index, day) in daysOfWeek(week).enumerated() where day.prefix(7) == first.prefix(7) {
                    grid.append(place(.day, day, dayNumber(day), monthFrame(row: row, column: index + 2, span: 1)))
                }
            }
            return years + grid
        case .week:
            // A week touches two months, and two years, at the most.
            let months = all(.month).enumerated().map { above(.month, $1, monthText($1), x: Self.left + CGFloat($0) * 242, width: 230) }
            let years = all(.year).enumerated().map { above(.year, $1, yearText($1), x: 516 + CGFloat($0) * 132, width: 120) }
            return months + years + all(.day).enumerated().map { index, day in
                place(.day, day, "\(weekdayName(day)), \(dateText(day))", cellHead(index, columns: isWide ? 4 : 2, rows: isWide ? 2 : 4))
            }
        case .day:
            return all(.week).map { above(.week, $0, shortWeekText($0), x: Self.left, width: 300) }
                + all(.month).map { above(.month, $0, monthText($0), x: 344, width: 250) }
                + all(.year).map { above(.year, $0, yearText($0), x: 606, width: 162) }
        }
    }

    private func daysOfWeek(_ week: String) -> [String] { days(.day, from: week, through: lastDay(of: .week, with: week)) }

    /// The head of a cell in an even grid over the body of the page. The rest of the cell is left to write in.
    private func cellHead(_ index: Int, columns: Int, rows: Int) -> CGRect {
        let width = (Self.width - Self.gap * CGFloat(columns - 1)) / CGFloat(columns)
        let height = (bodyBottom - Self.bodyTop - Self.gap * CGFloat(rows - 1)) / CGFloat(rows)
        return frame(x: Self.left + CGFloat(index % columns) * (width + Self.gap), y: Self.bodyTop + CGFloat(index / columns) * (height + Self.gap),
                     width: width, height: min(36, width / 5.5))
    }

    /// Always laid out for six weeks, the most a month touches. A link's arrow is as wide as the link is tall, so a day's
    /// link is kept low enough to leave room for its number.
    private func monthFrame(row: Int, column: Int, span: Int) -> CGRect {
        let top = Self.bodyTop + Self.weekdayHeight, height = (bodyBottom - top) / 6
        return frame(x: Self.left + CGFloat(column) * Self.monthColumn, y: top + CGFloat(row) * height,
                     width: CGFloat(span) * Self.monthColumn - Self.monthGap, height: min(height - Self.monthGap, (Self.monthColumn - Self.monthGap) * 0.42))
    }

    private func weekdayHeadings(_ month: String) -> [PageItem] {
        guard let week = days(.week, from: month, through: month).first else { return [] }
        return daysOfWeek(week).enumerated().map { index, day in
            textItem(weekdayName(day), fontSize: 16 * unit,
                     in: frame(x: Self.left + CGFloat(index + 2) * Self.monthColumn, y: Self.bodyTop, width: Self.monthColumn - Self.monthGap, height: 24))
        }
    }
}
