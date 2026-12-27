import Foundation

/// Only these footprints are legal. Use the failable raw-value initializer for
/// new input. Historical definitions may be incomplete or contain old values.
public enum WidgetGridSize: String, CaseIterable, Codable, Hashable, Sendable {
    case small, medium, large

    public var columns: Int { self == .small ? 1 : 2 }
    public var rows: Int { self == .large ? 2 : 1 }
    public var area: Int { columns * rows }

    public static func resolved(_ candidates: String?...) -> Self {
        for case let value? in candidates {
            if let size = Self(rawValue: value) { return size }
        }
        return .medium
    }
}

public struct WidgetGridPosition: Hashable, Codable, Sendable, Comparable {
    public var row: Int
    public var column: Int

    public init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.row, lhs.column) < (rhs.row, rhs.column)
    }
}

/// Each authorized binding contributes one item, including any reserved
/// placeholder. No grant, name or other private page content is needed.
public struct WidgetGridItem: Identifiable, Hashable, Sendable {
    public let id: String
    public var size: WidgetGridSize
    public var order: Int
    public var position: WidgetGridPosition?
    public var hidden: Bool

    public init(id: String, size: WidgetGridSize, order: Int = .max,
                position: WidgetGridPosition? = nil, hidden: Bool = false) {
        self.id = id
        self.size = size
        self.order = order
        self.position = position
        self.hidden = hidden
    }
}

/// A single area's immutable layout snapshot. Callers retain the persisted
/// snapshot when reflowing for another window and only save on an explicit edit.
public struct WidgetGrid: Equatable, Sendable {
    public enum Failure: Error, Equatable {
        case invalidColumns, capacity, invalidIdentity, invalidPosition, overlap, unavailable
    }

    public static let columnRange = 2...16
    public static let maxRows = 4096
    public static let maxItems = 1024
    public static let maxCells = 4096

    public let columns: Int
    public private(set) var items: [WidgetGridItem]
    private let indices: [String: Int]
    // One word per occupied row, including intervening empty rows. Check
    // bounds before any arithmetic involving a submitted position or span.
    private var occupied: [UInt16] = []

    public var rows: Int { occupied.count }

    public var visible: [WidgetGridItem] {
        items.filter { !$0.hidden }.sorted { $0.position! < $1.position! }
    }

    public subscript(_ id: String) -> WidgetGridItem? {
        indices[id].map { items[$0] }
    }

    /// Restore saved anchors first. Only legacy or displaced items are packed.
    public init(projecting items: [WidgetGridItem], columns: Int) throws {
        try self.init(items, columns: columns, repair: true)
    }

    /// Validate the complete proposed result, including unchanged reservations.
    /// A hidden item's old position may be shared but must still be in bounds.
    public init(validating items: [WidgetGridItem], columns: Int) throws {
        try self.init(items, columns: columns, repair: false)
    }

    private init(_ input: [WidgetGridItem], columns: Int, repair: Bool) throws {
        guard Self.columnRange.contains(columns) else { throw Failure.invalidColumns }
        guard input.count <= Self.maxItems else { throw Failure.capacity }
        var cells = 0
        for item in input {
            guard !item.id.isEmpty, item.id.utf8.count <= 256 else { throw Failure.invalidIdentity }
            if !item.hidden { cells += item.size.area }
        }
        guard cells <= Self.maxCells else { throw Failure.capacity }
        self.columns = columns
        items = input.sorted { ($0.order, $0.id) < ($1.order, $1.id) }
        var lookup: [String: Int] = [:]
        for (index, item) in items.enumerated() {
            guard lookup.updateValue(index, forKey: item.id) == nil else { throw Failure.invalidIdentity }
        }
        indices = lookup
        var deferred = [Int]()
        for i in items.indices {
            let item = items[i]
            if let anchor = item.position, fits(item.size, at: anchor) {
                if item.hidden { continue }
                if free(item.size, at: anchor) {
                    reserve(i, at: anchor)
                    continue
                }
                if !repair { throw Failure.overlap }
            } else if !repair && (!item.hidden || item.position != nil) {
                throw Failure.invalidPosition
            }
            items[i].position = nil
            if !item.hidden { deferred.append(i) }
        }

        // During a projection cells only become occupied, so no need to scan
        // earlier rows a second time for an identical footprint.
        var starts = [WidgetGridSize: Int]()
        for i in deferred {
            let size = items[i].size
            let target = try vacancy(size, startingAt: starts[size] ?? 0)
            reserve(i, at: target)
            starts[size] = target.row
        }
    }

    public func projected(to columns: Int) throws -> Self {
        if columns == self.columns { return self }
        return try Self(projecting: items, columns: columns)
    }

    public func placing(_ id: String, size: WidgetGridSize? = nil) throws -> Self {
        guard let item = self[id] else { throw Failure.unavailable }
        return try setting(id, size: size ?? item.size, hidden: false)
    }

    public func resizing(_ id: String, to size: WidgetGridSize) throws -> Self {
        guard let item = self[id] else { throw Failure.unavailable }
        return try setting(id, size: size, hidden: item.hidden)
    }

    public func hiding(_ id: String) throws -> Self {
        guard let item = self[id] else { throw Failure.unavailable }
        return try setting(id, size: item.size, hidden: true)
    }

    private func setting(_ id: String, size: WidgetGridSize, hidden: Bool) throws -> Self {
        guard let i = indices[id] else { throw Failure.unavailable }
        let item = items[i]
        if item.size == size && item.hidden == hidden { return self }
        var next = self
        if !item.hidden { next.release(i) }
        next.items[i].size = size
        next.items[i].hidden = hidden
        if hidden {
            if let anchor = item.position, !fits(size, at: anchor) { next.items[i].position = nil }
        } else if let anchor = item.position, next.free(size, at: anchor) {
            next.reserve(i, at: anchor)
        } else {
            let target = try next.vacancy(size)
            next.reserve(i, at: target)
        }
        return next
    }

    /// Use the same initial snapshot for every drag preview and its commit.
    /// Up to four colliders move. Everyone else retains their exact rectangle.
    public func moving(_ id: String, to target: WidgetGridPosition) throws -> Self {
        guard let i = indices[id], !items[i].hidden, let origin = items[i].position else {
            throw Failure.unavailable
        }
        let size = items[i].size
        guard fits(size, at: target) else { throw Failure.invalidPosition }
        guard origin != target else { return self }
        var next = self
        next.release(i)
        if next.free(size, at: target) {
            next.reserve(i, at: target)
            return next
        }
        let displaced = items.indices.filter { j in
            let item = items[j]
            guard j != i, !item.hidden, let p = item.position else { return false }
            return p.column < target.column + size.columns && p.column + item.size.columns > target.column
                && p.row < target.row + size.rows && p.row + item.size.rows > target.row
        }.sorted { a, b in
            (items[a].position!, items[a].id) < (items[b].position!, items[b].id)
        }
        for j in displaced { next.release(j) }
        next.reserve(i, at: target)
        for j in displaced {
            let neighbor = items[j]
            let slot = next.free(neighbor.size, at: origin)
                ? origin : try next.nearest(neighbor.size, to: neighbor.position!, within: max(rows, next.rows))
            next.reserve(j, at: slot)
        }
        return next
    }

    private func fits(_ size: WidgetGridSize, at p: WidgetGridPosition) -> Bool {
        p.column >= 0 && p.column <= columns - size.columns
            && p.row >= 0 && p.row <= Self.maxRows - size.rows
    }

    private func mask(_ size: WidgetGridSize, at p: WidgetGridPosition) -> UInt16 {
        (size.columns == 1 ? 1 : 3) << p.column
    }

    private func free(_ size: WidgetGridSize, at p: WidgetGridPosition) -> Bool {
        guard fits(size, at: p) else { return false }
        let bits = mask(size, at: p)
        for r in p.row..<(p.row + size.rows) where r < rows {
            if occupied[r] & bits != 0 { return false }
        }
        return true
    }

    private mutating func reserve(_ i: Int, at p: WidgetGridPosition) {
        let size = items[i].size
        let end = p.row + size.rows
        if rows < end { occupied.append(contentsOf: repeatElement(0, count: end - rows)) }
        let bits = mask(size, at: p)
        for r in p.row..<end { occupied[r] |= bits }
        items[i].position = p
    }

    private mutating func release(_ i: Int) {
        let size = items[i].size
        let p = items[i].position!
        let bits = mask(size, at: p)
        for r in p.row..<(p.row + size.rows) { occupied[r] &= ~bits }
        while occupied.last == 0 { occupied.removeLast() }
    }

    private func vacancy(_ size: WidgetGridSize, startingAt start: Int = 0) throws -> WidgetGridPosition {
        for row in start..<(Self.maxRows - size.rows + 1) {
            for column in 0...(columns - size.columns) {
                let p = WidgetGridPosition(row: row, column: column)
                if free(size, at: p) { return p }
            }
        }
        throw Failure.capacity
    }

    /// Prefer a complete vacancy within the old or newly reserved footprint.
    /// A closer row can tie at a different column, so compare both coordinates.
    private func nearest(_ size: WidgetGridSize, to anchor: WidgetGridPosition,
                         within height: Int) throws -> WidgetGridPosition {
        let lastRow = height - size.rows
        var best: (distance: Int, position: WidgetGridPosition)?
        for dy in 0...max(anchor.row, lastRow - anchor.row) {
            if let best, dy > best.distance { break }
            for row in [anchor.row - dy, anchor.row + dy] where row >= 0 && row <= lastRow {
                for column in 0...(columns - size.columns) {
                    let position = WidgetGridPosition(row: row, column: column)
                    let distance = dy + abs(column - anchor.column)
                    if let best, (distance, position) >= best { continue }
                    if free(size, at: position) { best = (distance, position) }
                }
            }
        }
        if let best { return best.position }
        return try vacancy(size, startingAt: max(0, lastRow + 1))
    }
}
