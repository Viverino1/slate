import CoreGraphics

nonisolated enum HandwrittenWords {
    struct Stroke {
        let bounds: CGRect
        let width: CGFloat

        var isSmallMark: Bool {
            bounds.height <= max(5, width * 1.45)
        }

        var searchBounds: CGRect {
            let padding = max(bounds.height * 0.65, width * 2, 5)
            return bounds.insetBy(dx: -padding, dy: -padding)
        }
    }

    static func expand(
        _ seeds: Set<Int>,
        strokeAt: (Int) -> Stroke?,
        nearby: (CGRect) -> [Int]
    ) -> Set<Int> {
        func owner(of mark: Stroke) -> Int? {
            var best: Int?
            var bestDistance = CGFloat.infinity
            // Assign dots and short marks to one letter so they cannot bridge separate words.
            for index in nearby(mark.bounds.insetBy(dx: -4, dy: -64)) {
                guard let body = strokeAt(index), !body.isSmallMark,
                      let distance = markDistance(mark, to: body), distance < bestDistance else { continue }
                best = index
                bestDistance = distance
            }
            return best
        }

        var expanded = seeds
        var bodies = Set<Int>()
        for index in seeds {
            guard let stroke = strokeAt(index) else { continue }
            if let body = stroke.isSmallMark ? owner(of: stroke) : index {
                bodies.insert(body)
            }
        }

        var pending = Array(bodies)
        expanded.formUnion(bodies)
        while let index = pending.popLast() {
            guard let stroke = strokeAt(index) else { continue }
            let search = stroke.searchBounds
            for neighbor in nearby(search) where !expanded.contains(neighbor) {
                guard let other = strokeAt(neighbor), search.intersects(other.bounds) else { continue }
                if other.isSmallMark {
                    if markDistance(other, to: stroke) != nil, owner(of: other) == index {
                        expanded.insert(neighbor)
                    }
                } else if sharesWord(stroke, other) {
                    expanded.insert(neighbor)
                    pending.append(neighbor)
                }
            }
        }
        return expanded
    }

    private static func sharesWord(_ a: Stroke, _ b: Stroke) -> Bool {
        let shorter = min(a.bounds.height, b.bounds.height)
        let taller = max(a.bounds.height, b.bounds.height)
        let height = min(taller, shorter * 1.6)
        let gap = max(a.bounds.minX - b.bounds.maxX, b.bounds.minX - a.bounds.maxX)
        let overlap = min(a.bounds.maxY, b.bounds.maxY) - max(a.bounds.minY, b.bounds.minY)
        let baselineGap = abs(a.bounds.maxY - b.bounds.maxY)
        return gap <= max(3, height * 0.31) && overlap >= shorter * 0.48
            && (baselineGap <= height * 0.48 || (gap <= 0 && overlap >= shorter * 0.85))
    }

    private static func markDistance(_ mark: Stroke, to body: Stroke) -> CGFloat? {
        let box = body.bounds
        let point = CGPoint(x: mark.bounds.midX, y: mark.bounds.midY)
        let horizontalGap = max(box.minX - point.x, point.x - box.maxX, 0)
        let verticalGap = max(box.minY - mark.bounds.maxY, mark.bounds.minY - box.maxY, 0)
        guard horizontalGap <= max(body.width * 0.75, 2), verticalGap <= box.height * 0.57,
              mark.bounds.width <= box.width + box.height * 0.45 else { return nil }
        return abs(point.x - box.midX) + verticalGap
    }
}
