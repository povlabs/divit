import Foundation

/// What adding dates to a planner changes: its period, pages for the new dates, and links to those on the pages it has.
/// It holds only what is new, so taking it back or making it again leaves ink and everything else as it is.
struct PlannerGrowth: Sendable {
    let before: Planner
    let after: Planner
    /// In page order, each with its place once they are all in.
    fileprivate(set) var pages: [(offset: Int, page: NotebookPage)]
    /// What each page already there gains, by its ID.
    let links: [UUID: [PageItem]]
}

extension Planner {
    /// The same planner for its own period, this one and every day between. Nothing else about it changes.
    func covering(from firstDay: String, through lastDay: String) throws -> Planner {
        func planner(_ first: String, _ last: String) throws -> Planner {
            try Planner(from: first, through: last, kinds: kinds, locale: Locale(identifier: localeIdentifier), weekStart: weekStart,
                        dateFormat: dateFormat, paperColor: paperColor, pageSize: pageSize)
        }
        let added = try planner(firstDay, lastDay)
        // Day keys sort by date.
        return try planner(min(self.firstDay, added.firstDay), max(self.lastDay, added.lastDay))
    }
}

extension NotebookManifest {
    /// What changes when the planner grows to cover these days too. A page its period already called for isn't made again,
    /// so one that was deleted stays deleted. Copies are neither linked to nor changed.
    func plannerGrowth(from firstDay: String, through lastDay: String) throws -> PlannerGrowth {
        guard let before = planner else { throw PlannerError.notAPlanner }
        let after = try before.covering(from: firstDay, through: lastDay)
        let originals = plannerOriginals
        var pageIDs = Dictionary(originals.map { ($0.entry, $0.id) }, uniquingKeysWith: { first, _ in first })
        let calledFor = Set(before.entries)
        let entries = after.entries.filter { !calledFor.contains($0) && pageIDs[$0] == nil }
        let newIDs = Dictionary(entries.map { ($0, UUID()) }, uniquingKeysWith: { first, _ in first })
        pageIDs.merge(newIDs) { existing, _ in existing }

        var links: [UUID: [PageItem]] = [:]
        for (entry, id) in originals where !newIDs.isEmpty {
            let gained = after.places(on: entry).compactMap { place in newIDs[place.entry].map { after.linkItem(place, to: $0) } }
            if !gained.isEmpty { links[id] = gained }
        }
        let placed = placing(entries.map { ($0, after.page(for: $0, linking: pageIDs)) }, beside: originals)
        return PlannerGrowth(before: before, after: after, pages: placed, links: links)
    }

    mutating func add(_ growth: PlannerGrowth) {
        planner = growth.after
        for (offset, page) in growth.pages { pages.insert(page, at: min(offset, pages.count)) }
        for index in pages.indices {
            if let links = growth.links[pages[index].id] { pages[index].items += links }
        }
    }

    /// Returns the growth with its pages as they were when they were taken out, for adding it again.
    mutating func remove(_ growth: PlannerGrowth) -> PlannerGrowth {
        planner = growth.before
        let added = Set(growth.pages.map { $0.page.id })
        var removed = growth
        removed.pages = pages.enumerated().filter { added.contains($0.element.id) }.map { (offset: $0.offset, page: $0.element) }
        pages.removeAll { added.contains($0.id) }
        for index in pages.indices {
            guard let links = growth.links[pages[index].id] else { continue }
            let gained = Set(links.map(\.id))
            pages[index].items.removeAll { gained.contains($0.id) }
        }
        return removed
    }

    /// The planner's own pages, in page order, without the copies.
    private var plannerOriginals: [(entry: PlannerEntry, id: UUID)] {
        pages.compactMap { page in
            guard let entry = page.plannerEntry, !entry.isCopy else { return nil }
            return (entry: entry, id: page.id)
        }
    }

    /// Where new pages go, given by date within each type: after the last page of their type dated before them, or else
    /// before the first one dated after. A type with no page left goes before the types that follow it, or at the end.
    private func placing(_ newPages: [(entry: PlannerEntry, page: NotebookPage)],
                         beside originals: [(entry: PlannerEntry, id: UUID)]) -> [(offset: Int, page: NotebookPage)] {
        var ahead: [UUID: [NotebookPage]] = [:], behind: [UUID: [NotebookPage]] = [:], atEnd: [NotebookPage] = []
        for kind in PlannerPageKind.allCases {
            let sameKind = originals.filter { $0.entry.kind == kind }.sorted { $0.entry.day < $1.entry.day }
            let laterKinds = Set(PlannerPageKind.allCases.drop { $0 != kind }.dropFirst())
            let following = sameKind.first ?? originals.first { laterKinds.contains($0.entry.kind) }
            for (entry, page) in newPages where entry.kind == kind {
                if let neighbour = sameKind.last(where: { $0.entry.day < entry.day }) {
                    behind[neighbour.id, default: []].append(page)
                } else if let following {
                    ahead[following.id, default: []].append(page)
                } else {
                    atEnd.append(page)
                }
            }
        }
        var order: [NotebookPage] = []
        for page in pages { order += (ahead[page.id] ?? []) + [page] + (behind[page.id] ?? []) }
        order += atEnd
        let added = Set(newPages.map { $0.page.id })
        return order.enumerated().filter { added.contains($0.element.id) }.map { (offset: $0.offset, page: $0.element) }
    }
}
