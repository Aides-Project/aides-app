import Foundation

/// Keep the saved SF identifier even on devices that cannot display it.
/// Only the desktop catalog decides which symbols are offered for selection.
public struct AreaIcon: RawRepresentable, Hashable, Codable, Identifiable, Sendable {
    public let rawValue: String
    public var id: Self { self }

    public init?(rawValue: String) {
        guard !rawValue.isEmpty, rawValue.utf8.count <= 128,
              rawValue.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }) else { return nil }
        self.rawValue = rawValue
    }

    private init(_ symbol: String) { rawValue = symbol }

    public static let folder = Self("folder")
    public static let briefcase = Self("briefcase")
    public static let book = Self("book")
    public static let star = Self("star")
    public static let heart = Self("heart")
    public static let house = Self("house")
    public static let leaf = Self("leaf")
    public static let sparkles = Self("sparkles")
    public static let graduationCap = Self("graduationcap")
    public static let hammer = Self("hammer")
    public static let paintbrush = Self("paintbrush")
    public static let globe = Self("globe")
    public static let calendar = Self("calendar")
    public static let clock = Self("clock")
    public static let tray = Self("tray")
    public static let bookmark = Self("bookmark")
    public static let camera = Self("camera")
    public static let film = Self("film")
    public static let headphones = Self("headphones")
    public static let bicycle = Self("bicycle")
    public static let car = Self("car")
    public static let airplane = Self("airplane")
    public static let sun = Self("sun.max")
    public static let mountain = Self("mountain.2")
    public static let pencil = Self("pencil.and.ruler")
    public static let code = Self("chevron.left.forwardslash.chevron.right")
    public static let chart = Self("chart.bar")
    public static let wallet = Self("wallet.bifold")
    public static let people = Self("person.2")
    public static let lightbulb = Self("lightbulb")
    public static let desktopcomputer = Self("desktopcomputer")
    public static let gamecontroller = Self("gamecontroller")
    public static let map = Self("map")
    public static let building = Self("building.2")
    public static let message = Self("message")
    public static let flag = Self("flag")

    // These two vocabularies are frozen. Earlier hosts and clients use
    // closed enums, so a single unknown value can break the whole snapshot.
    private static let original: Set<Self> = [
        .folder, .briefcase, .book, .star, .heart, .house, .leaf, .sparkles,
        .graduationCap, .hammer, .paintbrush, .globe
    ]
    package static let pairedSymbols = original.union([
        .calendar, .clock, .tray, .bookmark, .camera, .film, .headphones, .bicycle, .car, .airplane,
        .sun, .mountain, .pencil, .code, .chart, .wallet, .people, .lightbulb, .desktopcomputer,
        .gamecontroller, .map, .building, .message, .flag
    ])

    public var fallback: Self { Self.original.contains(self) ? self : .folder }
    package var pairedSymbol: Self { Self.pairedSymbols.contains(self) ? self : .folder }
}

public enum AreaTint: String, Codable, CaseIterable, Identifiable, Sendable {
    case monochrome, red, orange, yellow, green, mint, teal, blue, indigo, purple, pink, brown
    public var id: Self { self }

    package var pairedColor: Self {
        switch self {
        case .yellow: .orange
        case .mint: .teal
        case .indigo: .blue
        case .brown: .monochrome
        default: self
        }
    }
}

public struct Area: Codable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var icon: AreaIcon
    public var tint: AreaTint
    public fileprivate(set) var sortOrder: Int

    private enum CodingKeys: String, CodingKey {
        case id, name, icon, symbol, color, sortOrder, extendedSymbol, extendedColor
    }

    public init(id: UUID = UUID(), name: String, icon: AreaIcon, sortOrder: Int, tint: AreaTint = .monochrome) {
        self.id = id
        self.name = name
        self.icon = icon
        self.sortOrder = sortOrder
        self.tint = tint
    }

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        id = try box.decode(UUID.self, forKey: .id)
        name = try box.decode(String.self, forKey: .name)
        sortOrder = try box.decode(Int.self, forKey: .sortOrder)
        icon = try box.decodeIfPresent(AreaIcon.self, forKey: .extendedSymbol)
            ?? box.decodeIfPresent(AreaIcon.self, forKey: .symbol)
            ?? box.decode(AreaIcon.self, forKey: .icon)
        tint = try box.decodeIfPresent(AreaTint.self, forKey: .extendedColor)
            ?? box.decodeIfPresent(AreaTint.self, forKey: .color)
            ?? .monochrome
    }

    public func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encode(id, forKey: .id)
        try box.encode(name, forKey: .name)
        try box.encode(sortOrder, forKey: .sortOrder)
        try box.encode(icon.fallback, forKey: .icon)
        if icon.pairedSymbol != icon.fallback { try box.encode(icon.pairedSymbol, forKey: .symbol) }
        if tint.pairedColor != .monochrome { try box.encode(tint.pairedColor, forKey: .color) }
        if icon != icon.pairedSymbol { try box.encode(icon, forKey: .extendedSymbol) }
        if tint != tint.pairedColor { try box.encode(tint, forKey: .extendedColor) }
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
            var moved = item
            moved.sortOrder = offset
            return moved
        }
    }
}

public struct AreaDetails: Codable, Sendable {
    public let id: UUID?
    public let name: String
    public let icon: AreaIcon
    public let symbol: AreaIcon?
    public let color: AreaTint?
    // Always include both on new writes. This distinguishes a deliberate
    // reset to the projected folder/color from an old client's rename.
    private let extendedSymbol: AreaIcon?
    private let extendedColor: AreaTint?
    // Older clients do not supply a base snapshot. Keep their projected appearance semantics.
    package var expected: Area?

    public init(id: UUID? = nil, name: String, icon: AreaIcon, tint: AreaTint) {
        self.id = id
        self.name = name
        self.icon = icon.fallback
        self.symbol = icon.pairedSymbol
        self.color = tint.pairedColor
        self.extendedSymbol = icon
        self.extendedColor = tint
    }

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        id = try box.decodeIfPresent(UUID.self, forKey: .id)
        name = try box.decode(String.self, forKey: .name)
        icon = try box.decode(AreaIcon.self, forKey: .icon)
        symbol = try box.decodeIfPresent(AreaIcon.self, forKey: .symbol)
        color = try box.decodeIfPresent(AreaTint.self, forKey: .color)
        // Legacy requests used a closed enum. Only extendedSymbol accepts future identifiers.
        guard AreaIcon.pairedSymbols.contains(icon) else {
            throw DecodingError.dataCorruptedError(forKey: .icon, in: box, debugDescription: "Unknown legacy Area icon")
        }
        if let symbol, !AreaIcon.pairedSymbols.contains(symbol) {
            throw DecodingError.dataCorruptedError(forKey: .symbol, in: box, debugDescription: "Unknown legacy Area symbol")
        }
        extendedSymbol = try box.decodeIfPresent(AreaIcon.self, forKey: .extendedSymbol)
        extendedColor = try box.decodeIfPresent(AreaTint.self, forKey: .extendedColor)
        expected = try box.decodeIfPresent(Area.self, forKey: .expected)
    }

    package var selectedIcon: AreaIcon { extendedSymbol ?? symbol ?? icon }
    package var selectedTint: AreaTint { extendedColor ?? color ?? .monochrome }
    package var needsExtendedAppearance: Bool {
        selectedIcon != selectedIcon.pairedSymbol || selectedTint != selectedTint.pairedColor
    }

    package func applyAppearance(to area: inout Area) {
        let previous = symbol == nil ? area.icon.fallback : area.icon.pairedSymbol
        if extendedSymbol != nil || selectedIcon != previous { area.icon = selectedIcon }
        if extendedColor != nil || (color != nil && selectedTint != area.tint.pairedColor) { area.tint = selectedTint }
    }
}
