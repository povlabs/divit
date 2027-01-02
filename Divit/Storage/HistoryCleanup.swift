import Foundation
import os

/// Keeps the notebooks' history small: fewer versions the older they are, deleted pages for 30 days, and a limit on the
/// room it all takes. Files a version or a deleted page that stays still needs are never removed.
enum HistoryCleanup {
    /// 1 GB for the whole device. Deleted pages and each notebook's newest version may go over it.
    static let byteLimit = 1_073_741_824
    /// How long a version or a deleted page is kept.
    static let days = 30

    private static let hour: TimeInterval = 3600, day: TimeInterval = 24 * hour
    private static let log = Logger(category: "history")

    /// Thins versions, lets expired pages go, removes history whose notebook is gone, then applies the limit. Run at
    /// launch and after each new version or deleted page. Throws, with nothing removed, when the library can't be listed.
    static func run(root: StorageRoot, now: Date = .now, byteLimit: Int = HistoryCleanup.byteLimit) throws {
        try NotebookHistory.lock.withLock {
            let notebooks = Set(try root.listPackageIDs())
            var shelves: [HistoryShelf] = [], total = 0
            for history in try NotebookHistory.all(in: root) {
                // Looked for twice, in case a sync was swapping the notebook while the library was listed.
                guard notebooks.contains(history.id) || history.hasNotebook else {
                    try? FileManager.default.removeItem(at: history.directory)
                    continue
                }
                do {
                    var shelf = try HistoryShelf(history)
                    shelf.thin(at: now)
                    shelves.append(shelf)
                    total += shelf.files.values.reduce(0, +)
                } catch {
                    // A record that can't be read may still need any of the files.
                    log.error("history of \(history.id) is left as it is: \(error.localizedDescription)")
                    total += (try? history.files())?.values.reduce(0, +) ?? 0
                }
            }
            // What the notebooks hold too needs their manifests, which are only read when it matters.
            if total > byteLimit { makeRoom(in: &shelves, taking: bytesUsed(root: root), byteLimit: byteLimit) }
        }
    }

    /// What counts against the limit: history's files that the notebooks themselves no longer hold.
    static func bytesUsed(root: StorageRoot) -> Int {
        ((try? NotebookHistory.all(in: root)) ?? []).reduce(0) { used, history in
            let files = (try? history.files()) ?? [:], held = history.heldByNotebook(files.keys)
            return used + files.reduce(0) { held.contains($1.key) ? $0 : $0 + $1.value }
        }
    }

    static func isExpired(_ page: DeletedPage, at now: Date) -> Bool {
        now.timeIntervalSince(page.deletedAt) >= TimeInterval(days) * day
    }

    /// Which of a notebook's versions, newest first, have been kept long enough. The hours and days are the clock's, so
    /// what stays is the same however often this runs. The newest stays whatever its age.
    static func outdated(_ versions: [NotebookVersion], at now: Date, calendar: Calendar = .current) -> Set<UUID> {
        var hours: Set<Date> = [], days: Set<Date> = [], outdated: Set<UUID> = []
        for (index, version) in versions.enumerated() {
            let isLastOfHour = hours.insert(calendar.dateInterval(of: .hour, for: version.savedAt)?.start ?? version.savedAt).inserted
            let isLastOfDay = days.insert(calendar.startOfDay(for: version.savedAt)).inserted
            let stays = switch now.timeIntervalSince(version.savedAt) {
            case ..<hour: true
            case ..<day: isLastOfHour || version.reason == .restore
            case ..<(TimeInterval(Self.days) * day): isLastOfDay || version.reason == .restore
            default: false
            }
            if !stays, index > 0 { outdated.insert(version.id) }
        }
        return outdated
    }

    /// The oldest go first, whichever notebook they are of, but never a notebook's newest.
    private static func makeRoom(in shelves: inout [HistoryShelf], taking bytes: Int, byteLimit: Int) {
        var used = bytes
        guard used > byteLimit else { return }
        let oldest = shelves.indices
            .flatMap { index in shelves[index].versions.dropFirst().map { (shelf: index, version: $0.version) } }
            .sorted { $0.version.savedAt < $1.version.savedAt }
        let held = shelves.map { $0.history.heldByNotebook($0.files.keys) }
        for (index, version) in oldest {
            guard used > byteLimit else { return }
            let before = shelves[index].files
            shelves[index].remove(versions: [version.id])
            let after = shelves[index].files
            used -= before.reduce(0) { after[$1.key] != nil || held[index].contains($1.key) ? $0 : $0 + $1.value }
        }
    }
}

/// One notebook's history as it is cleaned up, every record read. It can't be made while one can't be.
private struct HistoryShelf {
    let history: NotebookHistory
    /// Newest first.
    private(set) var versions: [NotebookHistory.Record]
    private var pages: [NotebookHistory.PageRecord]
    private(set) var files: [String: Int]

    init(_ history: NotebookHistory) throws {
        self.history = history
        versions = try history.records(skippingDamaged: false)
        pages = try history.pageRecords(skippingDamaged: false)
        files = try history.files()
    }

    /// Takes out what has been kept long enough, and what a save cut short left.
    mutating func thin(at now: Date) {
        remove(versions: HistoryCleanup.outdated(versions.map(\.version), at: now),
               pages: Set(pages.map(\.deleted).filter { HistoryCleanup.isExpired($0, at: now) }.map(\.id)))
    }

    /// Takes these out, then every file no record left names. A record that can't be removed keeps its files.
    mutating func remove(versions oldVersions: Set<UUID>, pages oldPages: Set<UUID> = []) {
        let history = history
        versions.removeAll { oldVersions.contains($0.version.id) && history.removeRecord(of: $0.version.id) }
        pages.removeAll { oldPages.contains($0.deleted.id) && history.removeRecord(ofPage: $0.deleted.id) }
        var needed: Set<String> = []
        for record in versions { needed.formUnion(NotebookHistory.files(of: record)) }
        for record in pages { needed.formUnion(NotebookHistory.files(of: record)) }
        files = files.filter { needed.contains($0.key) || !history.remove($0.key) }
    }
}
