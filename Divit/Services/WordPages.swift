import CoreGraphics

/// Divides the one long page that the system makes of a Word file. All places are measured down from its top.
enum WordPages {
    /// Where one long page is cut, from top to bottom. An empty slice is a blank page, left by two breaks at one place.
    /// boxes: top and bottom of each text line, picture and table row. breaks: where a page break stood.
    ///
    /// A cut goes above a box that would cross the foot of the page. Boxes that overlap stay together, and ones that are
    /// together taller than a page are cut at its foot. A break beside a box takes effect below it.
    static func slices(height: CGFloat, page: CGFloat, boxes: [ClosedRange<CGFloat>], breaks: [CGFloat]) -> [Range<CGFloat>] {
        let height = max(height, 0)
        guard page > 0 else { return [0..<height] }
        // A box taller than a page is left out, so the lines inside it decide.
        let blocks = joined(boxes.filter { $0.upperBound - $0.lowerBound <= page })
        /// The block that a cut at `place` would go through.
        func block(across place: CGFloat) -> ClosedRange<CGFloat>? {
            var low = 0, high = blocks.count
            while low < high {
                let middle = (low + high) / 2
                if blocks[middle].upperBound > place { high = middle } else { low = middle + 1 }
            }
            return low < blocks.count && blocks[low].lowerBound < place ? blocks[low] : nil
        }

        let stops = breaks.map { place in min(max(block(across: place)?.upperBound ?? place, 0), height) }.sorted()
        var slices: [Range<CGFloat>] = [], start: CGFloat = 0
        for stop in stops + [height] {
            while stop - start > page {
                let foot = start + page
                let end = block(across: foot).map(\.lowerBound).flatMap { $0 > start ? $0 : nil } ?? foot
                slices.append(start..<end)
                start = end
            }
            slices.append(start..<stop)
            start = stop
        }
        return slices
    }

    /// The slices that become pages: all but those with only the space left over after a page's last line.
    static func pages(height: CGFloat, page: CGFloat, boxes: [ClosedRange<CGFloat>], breaks: [CGFloat]) -> [Range<CGFloat>] {
        let starts = Set([0] + breaks), blocks = joined(boxes)
        var next = blocks[...]
        return slices(height: height, page: page, boxes: boxes, breaks: breaks).filter { slice in
            next = next.drop { $0.upperBound <= slice.lowerBound }
            return starts.contains(slice.lowerBound) || next.first.map { $0.lowerBound < slice.upperBound } ?? false
        }
    }

    /// The boxes from top to bottom, with those that overlap made into one.
    private static func joined(_ boxes: [ClosedRange<CGFloat>]) -> [ClosedRange<CGFloat>] {
        boxes.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { blocks, box in
            if let last = blocks.last, box.lowerBound < last.upperBound {
                blocks[blocks.count - 1] = last.lowerBound...max(last.upperBound, box.upperBound)
            } else {
                blocks.append(box)
            }
        }
    }
}
