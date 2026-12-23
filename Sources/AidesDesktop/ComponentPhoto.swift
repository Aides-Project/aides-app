import AidesCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension ComponentClient {
    func usesApplePhotos(_ page: ComponentJSON) -> Bool {
        guard page.text("kind") == "view", let id = page["connector"],
              let connector = bindings.first(where: { $0["id"] == id }) else { return false }
        if connector["apple"]?.text("profile") == ComponentPhotoAction.profile { return true }
        let item = installations.first { $0["id"] == page["installation"] }
        return item?["connectors"]?[connector.text("entry")]?.items("operations").contains {
            $0["execution"]?["profile"]?.text("id") == ComponentPhotoAction.profile
        } == true
    }
}

enum ComponentPhotoAction: String, CaseIterable {
    case pick, file, list, preview, classify, `import`, createalbum, addtoalbum, removefromalbum, export
    static let profile = "apple.photos"

    var operation: String {
        switch self {
        case .file: "pick"
        case .preview, .classify: "get"
        default: rawValue
        }
    }

    var requiresApproval: Bool {
        AppleRoute.resolve(profile: Self.profile, operation: operation)?.requiresApproval ?? true
    }

    // Only the current selection can supply handles. In particular, a package
    // cannot substitute its own ID or request classification on Preview.
    var inputs: [String: ComponentJSON] {
        var reference: [String: ComponentJSON] = ["id": .string("$state.id"), "version": .string("$state.version")]
        switch self {
        case .pick, .file: return ["source": .string(self == .pick ? "photos" : "file")]
        case .list: return ["from": .string("$state.from"), "to": .string("$state.to"), "offset": .string("$state.offset")]
        case .preview, .classify: reference["mode"] = .string(rawValue)
        case .createalbum: return ["name": .string("$state.albumName")]
        case .export: reference["name"] = .string("$state.filename")
        case .import, .addtoalbum, .removefromalbum: break
        }
        return reference
    }

    @MainActor
    func enabled(page: ComponentPage, binding: ComponentJSON, connector: ComponentJSON, client: ComponentClient) -> Bool {
        guard connector["apple"]?.strings("actions").contains(operation) == true,
              let action = page.action(rawValue), action.text("operation") == operation,
              action["input"] == .object(inputs),
              let op = client.nativeHostOperation(action, page: binding),
              let route = AppleRoute.resolve(op, caller: "view"), route.profile == Self.profile,
              let schema = op["input"]?["properties"]?.objectValue else { return false }
        return Set(schema.keys) == Set(inputs.keys)
    }

    static func validName(_ value: String, jpeg: Bool = false) -> Bool {
        guard (1...96).contains(value.utf8.count), value == value.trimmed,
              value.rangeOfCharacter(from: .controlCharacters) == nil,
              !value.unicodeScalars.contains(where: { $0.properties.isBidiControl }) else { return false }
        return !jpeg || (!value.hasPrefix(".") && value.lowercased().hasSuffix(".jpg")
                         && (try? ComponentFilePin.validate(value)) != nil)
    }
}

/// Only a projection of a single short-lived selection lives in the panel.
/// Neither the original wire image nor the opaque IDs enter page state.
struct ComponentPhoto: Identifiable, Equatable {
    enum Source: String { case photos, file, album }
    enum Status: String { case local, unknown, cloudOnly }
    let id: String
    let version: String
    let source: Source
    let width: Int
    let height: Int
    let date: Date?
    let status: Status
    let vision: Bool

    init(_ value: ComponentJSON) throws {
        guard UUID(uuidString: value.fieldID) != nil, UUID(uuidString: value.text("version")) != nil,
              let source = Source(rawValue: value.text("source")), let status = Status(rawValue: value.text("status")),
              let width = value["width"]?.intValue, width > 0, let height = value["height"]?.intValue, height > 0
        else { throw ServerError.invalidResponse }
        id = value.fieldID
        version = value.text("version")
        self.source = source
        self.width = width
        self.height = height
        self.status = status
        vision = value.flag("vision")
        if value["date"] != nil {
            guard value.text("date").hasSuffix("Z"),
                  let date = try? Date(value.text("date"), strategy: .iso8601) else { throw ServerError.invalidResponse }
            self.date = date
        } else { date = nil }
    }

    func matches(_ item: ComponentPhoto) -> Bool {
        id == item.id && version == item.version && source == item.source && width == item.width &&
        height == item.height && date == item.date && vision == item.vision
    }

    static func thumbnail(_ value: ComponentJSON) throws -> CGImage {
        guard let encoded = value["preview"]?.stringValue, encoded.utf8.count <= 262_144,
              let data = Data(base64Encoded: encoded), data.count <= 192 << 10,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...384).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...384).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                  [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == width, image.height == height, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { throw ServerError.invalidResponse }
        return image
    }

    struct Classification: Equatable {
        let label: String
        let confidence: Double

        static func read(_ value: ComponentJSON) throws -> [Self] {
            guard let labels = value["labels"]?.arrayValue, labels.count <= 5 else { throw ServerError.invalidResponse }
            return try labels.map { entry in
                let label = entry.text("label")
                guard (1...96).contains(label.count), label.utf8.count <= 384, !label.trimmed.isEmpty,
                      label.rangeOfCharacter(from: .controlCharacters) == nil,
                      !label.unicodeScalars.contains(where: { $0.properties.isBidiControl }),
                      case let .number(confidence) = entry["confidence"], (0...1).contains(confidence)
                else { throw ServerError.invalidResponse }
                return Self(label: label, confidence: confidence)
            }
        }
    }
}

struct ComponentPhotoDates {
    static let utc = TimeZone.gmt
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        return calendar
    }()
    var from: Date
    var to: Date

    init(today: Date = .now) {
        to = Self.calendar.startOfDay(for: today)
        from = to.addingTimeInterval(-29 * 86_400)
    }

    var valid: Bool {
        (0...365 * 86_400).contains(to.timeIntervalSince(from))
    }

    func fields(offset: Int) -> ComponentJSON {
        let day = Date.ISO8601FormatStyle(timeZone: Self.utc).year().month().day()
        return .object(["from": .string(day.format(from)), "to": .string(day.format(to)), "offset": .number(Double(offset))])
    }
}
