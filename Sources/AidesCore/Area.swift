import Foundation

public enum AreaIcon: String, Codable, CaseIterable, Identifiable, Sendable {
    case folder, briefcase, book, star, heart, house, leaf, sparkles
    case graduationCap = "graduationcap"
    case hammer, paintbrush, globe
    case calendar, clock, tray, bookmark, camera, film, headphones, bicycle, car, airplane
    case sun = "sun.max"
    case mountain = "mountain.2"
    case pencil = "pencil.and.ruler"
    case code = "chevron.left.forwardslash.chevron.right"
    case chart = "chart.bar"
    case wallet = "wallet.bifold"
    case people = "person.2"
    case lightbulb, desktopcomputer, gamecontroller, map, building = "building.2"
    case message, flag

    public var id: Self { self }

    /// Older paired clients decode a closed enum. Keep their wire field valid.
    public var fallback: Self {
        switch self {
        case .folder, .briefcase, .book, .star, .heart, .house, .leaf, .sparkles,
             .graduationCap, .hammer, .paintbrush, .globe: self
        default: .folder
        }
    }
}

public enum AreaTint: String, Codable, CaseIterable, Identifiable, Sendable {
    case monochrome, red, orange, green, teal, blue, purple, pink
    public var id: Self { self }
}

public struct Area: Codable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    private var legacyIcon: AreaIcon
    private var symbol: AreaIcon?
    private var color: AreaTint?
    public var icon: AreaIcon {
        get { symbol ?? legacyIcon }
        set { legacyIcon = newValue.fallback; symbol = newValue == legacyIcon ? nil : newValue }
    }
    public var tint: AreaTint {
        get { color ?? .monochrome }
        set { color = newValue == .monochrome ? nil : newValue }
    }
    public private(set) var sortOrder: Int

    enum CodingKeys: String, CodingKey {
        case id, name, legacyIcon = "icon", symbol, color, sortOrder
    }

    public init(id: UUID = UUID(), name: String, icon: AreaIcon, sortOrder: Int, tint: AreaTint = .monochrome) {
        self.id = id
        self.name = name
        self.legacyIcon = icon.fallback
        self.sortOrder = sortOrder
        self.icon = icon
        self.tint = tint
    }

    public static func ordered(_ areas: [Area]) -> [Area] {
        areas.sorted { $0.sortOrder == $1.sortOrder ? $0.id.uuidString < $1.id.uuidString : $0.sortOrder < $1.sortOrder }
    }
}

public struct AreaMove: Codable, Sendable {
    let previous: [UUID]
    let id: UUID
    let up: Bool

    public init(in areas: [Area], id: UUID, up: Bool) {
        previous = Area.ordered(areas).map(\.id)
        self.id = id
        self.up = up
    }

    public func applying(to areas: [Area]) -> [Area]? {
        var next = Area.ordered(areas)
        guard next.map(\.id) == previous, let index = previous.firstIndex(of: id) else { return nil }
        let destination = index + (up ? -1 : 1)
        guard next.indices.contains(destination) else { return nil }
        next.swapAt(index, destination)
        return next.enumerated().map { offset, item in
            Area(id: item.id, name: item.name, icon: item.icon, sortOrder: offset, tint: item.tint)
        }
    }
}

public struct AreaDetails: Codable, Sendable {
    public let id: UUID?
    public let name: String
    public let icon: AreaIcon
    public let symbol: AreaIcon?
    public let color: AreaTint?

    public init(id: UUID? = nil, name: String, icon: AreaIcon, tint: AreaTint) {
        self.id = id
        self.name = name
        self.icon = icon.fallback
        self.symbol = icon
        self.color = tint
    }
}
