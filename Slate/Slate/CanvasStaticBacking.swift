import CoreGraphics
import Foundation
import UIKit

nonisolated struct SpatialCellKey: Hashable, Sendable {
    let x: Int
    let y: Int
}

nonisolated final class SpatialGrid: @unchecked Sendable {
    static let cellSize: CGFloat = 512

    private let strokeCells: [SpatialCellKey: [Int]]
    private let pageCells: [SpatialCellKey: [Int]]
    private let globalStrokeIndices: [Int]
    private let globalPageIndices: [Int]
    private let strokeCount: Int
    private let pageCount: Int

    init(strokes: [InkStroke], pages: [CanvasPDFPage],
         hiddenStrokeIDs: Set<UUID> = [], hiddenPageIDs: Set<UUID> = []) {
        strokeCount = strokes.count
        pageCount = pages.count

        var sCells: [SpatialCellKey: [Int]] = [:]
        var sGlobal: [Int] = []
        sCells.reserveCapacity(max(8, strokes.count / 6))

        for (index, stroke) in strokes.enumerated() where !hiddenStrokeIDs.contains(stroke.id) {
            let bounds = stroke.bounds
            let minX = Int(floor(bounds.minX / Self.cellSize))
            let maxX = Int(floor(bounds.maxX / Self.cellSize))
            let minY = Int(floor(bounds.minY / Self.cellSize))
            let maxY = Int(floor(bounds.maxY / Self.cellSize))
            let spanCount = (maxX - minX + 1) * (maxY - minY + 1)
            if spanCount > 64 || !bounds.isFiniteRect {
                sGlobal.append(index)
                continue
            }
            for cy in minY...maxY {
                for cx in minX...maxX {
                    sCells[SpatialCellKey(x: cx, y: cy), default: []].append(index)
                }
            }
        }

        var pCells: [SpatialCellKey: [Int]] = [:]
        var pGlobal: [Int] = []
        pCells.reserveCapacity(pages.count * 4)

        for (index, page) in pages.enumerated() where !hiddenPageIDs.contains(page.id) {
            let frame = page.frame
            let minX = Int(floor(frame.minX / Self.cellSize))
            let maxX = Int(floor(frame.maxX / Self.cellSize))
            let minY = Int(floor(frame.minY / Self.cellSize))
            let maxY = Int(floor(frame.maxY / Self.cellSize))
            let spanCount = (maxX - minX + 1) * (maxY - minY + 1)
            if spanCount > 128 || !frame.isFiniteRect {
                pGlobal.append(index)
                continue
            }
            for cy in minY...maxY {
                for cx in minX...maxX {
                    pCells[SpatialCellKey(x: cx, y: cy), default: []].append(index)
                }
            }
        }

        strokeCells = sCells
        pageCells = pCells
        globalStrokeIndices = sGlobal
        globalPageIndices = pGlobal
    }

    func strokeIndices(in rect: CGRect) -> [Int] {
        guard strokeCount > 0, !rect.isNull, !rect.isEmpty else { return [] }
        let minX = Int(floor(rect.minX / Self.cellSize))
        let maxX = Int(floor(rect.maxX / Self.cellSize))
        let minY = Int(floor(rect.minY / Self.cellSize))
        let maxY = Int(floor(rect.maxY / Self.cellSize))

        if minX == maxX, minY == maxY {
            let cell = strokeCells[SpatialCellKey(x: minX, y: minY)] ?? []
            if globalStrokeIndices.isEmpty { return cell }
            if cell.isEmpty { return globalStrokeIndices }
            return mergeSortedUnique(cell, globalStrokeIndices)
        }

        var seen = Set<Int>()
        for cy in minY...maxY {
            for cx in minX...maxX {
                if let list = strokeCells[SpatialCellKey(x: cx, y: cy)] {
                    seen.formUnion(list)
                }
            }
        }
        seen.formUnion(globalStrokeIndices)
        return seen.isEmpty ? [] : seen.sorted()
    }

    func pageIndices(in rect: CGRect) -> [Int] {
        guard pageCount > 0, !rect.isNull, !rect.isEmpty else { return [] }
        let minX = Int(floor(rect.minX / Self.cellSize))
        let maxX = Int(floor(rect.maxX / Self.cellSize))
        let minY = Int(floor(rect.minY / Self.cellSize))
        let maxY = Int(floor(rect.maxY / Self.cellSize))

        if minX == maxX, minY == maxY {
            let cell = pageCells[SpatialCellKey(x: minX, y: minY)] ?? []
            if globalPageIndices.isEmpty { return cell }
            if cell.isEmpty { return globalPageIndices }
            return mergeSortedUnique(cell, globalPageIndices)
        }

        var seen = Set<Int>()
        for cy in minY...maxY {
            for cx in minX...maxX {
                if let list = pageCells[SpatialCellKey(x: cx, y: cy)] {
                    seen.formUnion(list)
                }
            }
        }
        seen.formUnion(globalPageIndices)
        return seen.isEmpty ? [] : seen.sorted()
    }

    private func mergeSortedUnique(_ a: [Int], _ b: [Int]) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(a.count + b.count)
        var i = 0
        var j = 0
        while i < a.count, j < b.count {
            if a[i] < b[j] {
                result.append(a[i])
                i += 1
            } else if b[j] < a[i] {
                result.append(b[j])
                j += 1
            } else {
                result.append(a[i])
                i += 1
                j += 1
            }
        }
        while i < a.count {
            result.append(a[i])
            i += 1
        }
        while j < b.count {
            result.append(b[j])
            j += 1
        }
        return result
    }
}

nonisolated private extension CGRect {
    var isFiniteRect: Bool {
        minX.isFinite && minY.isFinite && width.isFinite && height.isFinite
    }
}
