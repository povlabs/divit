import Foundation

/// The types of page a planner has, in the order they stand in it. Raw values are stored in notebooks.
enum PlannerPageKind: String, CaseIterable, Sendable {
    case year, month, week, day

    fileprivate var unit: Calendar.Component {
        switch self {
        case .year: .year
        case .month: .month
        case .week: .weekOfYear
        case .day: .day
        }
    }
}

/// How a planner writes its dates: as its region does, or in a set order. Raw values are stored in notebooks.
enum PlannerDateFormat: String, CaseIterable, Sendable { case region, dayMonthYear, monthDayYear, yearMonthDay }

enum PlannerError: Error, Equatable {
    case badDate(String)
    case endsBeforeItStarts
    case noPageKinds
    case notAPlanner
}

extension PlannerError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .badDate(let day): String(localized: "\(day) isn't a real date.")
        case .endsBeforeItStarts: String(localized: "The planner ends before it starts.")
        case .noPageKinds: String(localized: "Choose at least one type of page.")
        case .notAPlanner: String(localized: "This notebook isn't a planner.")
        }
    }
}

/// What a planner notebook is made from. The locale and the start of the week are settled when it is made, so a later
/// change of region doesn't reshape it. Days are "yyyy-MM-dd" keys on the Gregorian calendar.
struct Planner: Sendable, Hashable {
    let firstDay: String
    let lastDay: String
    let kinds: Set<PlannerPageKind>
    let weekStart: Locale.Weekday
    let dateFormat: PlannerDateFormat
    let localeIdentifier: String
    let paperColor: PaperColor
    let pageSize: PageSize

    /// A nil week start takes the locale's.
    init(from firstDay: String, through lastDay: String, kinds: Set<PlannerPageKind> = Set(PlannerPageKind.allCases),
         locale: Locale = .current, weekStart: Locale.Weekday? = nil, dateFormat: PlannerDateFormat = .region,
         paperColor: PaperColor = .white, pageSize: PageSize = .letter) throws {
        guard let first = Self.date(firstDay) else { throw PlannerError.badDate(firstDay) }
        guard let last = Self.date(lastDay) else { throw PlannerError.badDate(lastDay) }
        guard first <= last else { throw PlannerError.endsBeforeItStarts }
        guard !kinds.isEmpty else { throw PlannerError.noPageKinds }
        self.firstDay = firstDay
        self.lastDay = lastDay
        self.kinds = kinds
        self.weekStart = weekStart ?? locale.firstDayOfWeek
        self.dateFormat = dateFormat
        localeIdentifier = locale.identifier
        self.paperColor = paperColor
        self.pageSize = pageSize
    }
}

// MARK: Days

extension Planner {
    /// Days are counted in GMT, which has no clock changes.
    private static let gregorian = ActivityFile.gregorian(.gmt)

    private static func date(_ day: String) -> Date? { ActivityFile.date(forKey: day, calendar: gregorian) }

    private static func key(_ date: Date) -> String { ActivityFile.dayKey(for: date, calendar: gregorian) }

    private var calendar: Calendar {
        var calendar = Self.gregorian
        calendar.firstWeekday = switch weekStart {
        case .sunday: 1
        case .monday: 2
        case .tuesday: 3
        case .wednesday: 4
        case .thursday: 5
        case .friday: 6
        case .saturday: 7
        @unknown default: 1
        }
        return calendar
    }

    /// The first day of every year, month or week that touches the days from `first` through `last`, or each day itself.
    func days(_ kind: PlannerPageKind, from first: String, through last: String) -> [String] {
        guard let first = Self.date(first), let last = Self.date(last) else { return [] }
        let calendar = calendar
        var days: [String] = [], next = calendar.dateInterval(of: kind.unit, for: first)?.start
        while let day = next, day <= last {
            days.append(Self.key(day))
            next = calendar.date(byAdding: kind.unit, value: 1, to: day)
        }
        return days
    }

    /// The last day of the year, month or week that `day` is in.
    func lastDay(of kind: PlannerPageKind, with day: String) -> String {
        guard let date = Self.date(day), let end = calendar.dateInterval(of: kind.unit, for: date)?.end else { return day }
        return Self.key(end.addingTimeInterval(-1))
    }
}

// MARK: Dates as text

extension Planner {
    private var locale: Locale { Locale(identifier: localeIdentifier) }

    /// A day as the planner writes it.
    func dateText(_ day: String) -> String {
        switch dateFormat {
        case .region: text(day, style(date: .long))
        case .dayMonthYear: text(day, verbatim("\(day: .defaultDigits) \(month: .wide) \(year: .defaultDigits)"))
        case .monthDayYear: text(day, verbatim("\(month: .wide) \(day: .defaultDigits), \(year: .defaultDigits)"))
        case .yearMonthDay: day
        }
    }

    /// The first and last day of the week that starts on `day`, without their years.
    func shortWeekText(_ day: String) -> String {
        "\(shortDateText(day)) – \(shortDateText(lastDay(of: .week, with: day)))"
    }

    private func shortDateText(_ day: String) -> String {
        switch dateFormat {
        case .region: text(day, style().month(.abbreviated).day())
        case .dayMonthYear: text(day, verbatim("\(day: .defaultDigits) \(month: .abbreviated)"))
        case .monthDayYear: text(day, verbatim("\(month: .abbreviated) \(day: .defaultDigits)"))
        case .yearMonthDay: String(day.dropFirst(5))
        }
    }

    func yearText(_ day: String) -> String {
        dateFormat == .yearMonthDay ? String(day.prefix(4)) : text(day, style().year())
    }

    func monthText(_ day: String) -> String {
        dateFormat == .yearMonthDay ? String(day.prefix(7)) : text(day, style().month(.wide).year())
    }

    func monthName(_ day: String) -> String { text(day, style().month(.wide)) }

    func weekdayName(_ day: String, _ width: Date.FormatStyle.Symbol.Weekday = .abbreviated) -> String { text(day, style().weekday(width)) }

    func dayNumber(_ day: String) -> String { text(day, verbatim("\(day: .defaultDigits)")) }

    private func style(date: Date.FormatStyle.DateStyle? = nil) -> Date.FormatStyle {
        Date.FormatStyle(date: date, locale: locale, calendar: Self.gregorian, timeZone: .gmt)
    }

    private func verbatim(_ format: Date.FormatString) -> Date.VerbatimFormatStyle {
        Date.VerbatimFormatStyle(format: format, locale: locale, timeZone: .gmt, calendar: Self.gregorian)
    }

    private func text<Style: FormatStyle>(_ day: String, _ style: Style) -> String where Style.FormatInput == Date, Style.FormatOutput == String {
        Self.date(day).map(style.format) ?? day
    }
}

// MARK: In the manifest

/// What a planner page is for: its type, and the first day of the year, month or week it shows, or the day itself.
struct PlannerEntry: Sendable, Hashable {
    var kind: PlannerPageKind
    var day: String
    /// A copy someone made of the planner's own page.
    var isCopy = false
}

extension NotebookPage {
    /// Set on a planner's pages. Older builds keep it as an unknown key. It is apart from `day`, which is the journal's.
    var plannerEntry: PlannerEntry? {
        get {
            guard let object = extra["planner"]?.objectValue, let kind = object["kind"]?.stringValue.flatMap(PlannerPageKind.init(rawValue:)),
                  let day = object["day"]?.stringValue else { return nil }
            return PlannerEntry(kind: kind, day: day, isCopy: object["copy"]?.boolValue ?? false)
        }
        set {
            guard let newValue else {
                extra["planner"] = nil
                return
            }
            var object = extra["planner"]?.objectValue ?? [:]
            object["kind"] = .string(newValue.kind.rawValue)
            object["day"] = .string(newValue.day)
            object["copy"] = newValue.isCopy ? .bool(true) : nil
            extra["planner"] = .object(object)
        }
    }
}

extension NotebookManifest {
    /// Set on a notebook made as a planner. Older builds keep it as an unknown key. Nil when a newer version's settings can't all be read.
    var planner: Planner? {
        get { extra["planner"]?.objectValue.flatMap(Planner.init(object:)) }
        set {
            extra["planner"] = newValue.map { .object((extra["planner"]?.objectValue ?? [:]).merging($0.object) { $1 }) }
        }
    }
}

private extension Planner {
    init?(object: [String: JSONValue]) {
        guard let first = object["from"]?.stringValue, let last = object["through"]?.stringValue,
              let names = object["pages"]?.arrayValue, case let kinds = names.compactMap({ $0.stringValue.flatMap(PlannerPageKind.init(rawValue:)) }),
              kinds.count == names.count, let locale = object["locale"]?.stringValue,
              let weekStart = object["weekStart"]?.stringValue.flatMap(Locale.Weekday.init(rawValue:)),
              let dateFormat = object["dateFormat"]?.stringValue.flatMap(PlannerDateFormat.init(rawValue:)),
              let paperColor = object["paperColor"]?.stringValue.flatMap(PaperColor.init(rawValue:)),
              let pageSize = object["pageSize"]?.stringValue.flatMap(PageSize.init(rawValue:)),
              let planner = try? Planner(from: first, through: last, kinds: Set(kinds), locale: Locale(identifier: locale), weekStart: weekStart,
                                         dateFormat: dateFormat, paperColor: paperColor, pageSize: pageSize) else { return nil }
        self = planner
    }

    var object: [String: JSONValue] {
        ["from": .string(firstDay), "through": .string(lastDay),
         "pages": .array(PlannerPageKind.allCases.filter(kinds.contains).map { .string($0.rawValue) }),
         "locale": .string(localeIdentifier), "weekStart": .string(weekStart.rawValue), "dateFormat": .string(dateFormat.rawValue),
         "paperColor": .string(paperColor.rawValue), "pageSize": .string(pageSize.rawValue)]
    }
}
