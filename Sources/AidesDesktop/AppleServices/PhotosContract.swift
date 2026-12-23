import AidesCore
import Foundation

struct PhotosAlbum: Codable, Equatable, Sendable {
    let identifier: String
    let title: String
    let canAdd: Bool
    let canRemove: Bool
}

/// Only this immutable state lives beyond a desktop session. No selected
/// photos, thumbnails, classification results or asset identifiers persist.
struct PhotosGrant: AppleBookmarkRecord {
    let grant: AppleFileGrant
    let device: AppleFileDevice
    let area: UUID
    let project: UUID?
    let installation: UUID
    let component: String
    let actions: Set<String>
    let album: PhotosAlbum?
    let destination: PhotosAlbum?
    let folder: IWorkEntry?
    let vision: Bool

    static let albumActions: Set<String> = ["list", "addtoalbum", "removefromalbum", "createalbum"]
    static let operations = ["pick", "get", "export", "import", "list", "createalbum", "addtoalbum", "removefromalbum"]

    static func validate(_ request: AppleSourceRequest) throws {
        let call = request.invocation
        let actions = Set(request.actions)
        guard call.profile == "apple.photos", call.authorization, call.operation == "selectSource",
              call.caller == "view", !call.mutation, call.resource.isEmpty,
              call.input == .object(["actions": .array(request.actions.map(ComponentJSON.string))]),
              !actions.isEmpty, actions.count == request.actions.count, actions.isSubset(of: operations),
              actions.isDisjoint(with: ["addtoalbum", "removefromalbum"]) || actions.contains("list"),
              !actions.contains("import") || actions.contains("pick"),
              actions.isDisjoint(with: ["get", "export"]) || !actions.isDisjoint(with: ["pick", "list"])
        else { throw AppleFailure.invalid }
    }

    init(_ request: AppleSourceRequest, album: PhotosAlbum?, destination: PhotosAlbum?, folder: IWorkEntry?, vision: Bool) throws {
        try Self.validate(request)
        let call = request.invocation
        actions = Set(request.actions)
        guard actions.contains("list") == (album != nil), actions.contains("export") == (folder != nil),
              actions.contains("addtoalbum") == (destination != nil),
              destination == nil || (destination?.canAdd == true && destination?.identifier != album?.identifier),
              !actions.contains("removefromalbum") || album?.canRemove == true, !vision || actions.contains("get")
        else { throw AppleFailure.unauthorized }
        grant = .init(binding: call.binding, generation: call.generation, resource: UUID(), profile: call.profile)
        device = .init(workspace: call.workspace, target: call.target)
        area = call.area
        project = call.project
        installation = call.installation
        component = call.component
        self.album = album
        self.destination = destination
        self.folder = folder
        self.vision = vision
    }

    func permits(_ call: AppleInvocation) -> Bool {
        !call.authorization && call.caller == "view" && call.profile == grant.profile &&
        call.resource == grant.resource.uuidString && call.generation == grant.generation &&
        call.binding == grant.binding && call.workspace == device.workspace && call.target == device.target &&
        area == call.area && (project == nil || call.project == project) && installation == call.installation &&
        component == call.component && actions.contains(call.operation)
    }
}

struct PhotosPage: Sendable {
    let start: Date
    let end: Date // exclusive
    let offset: Int
    static let size = 20

    init(_ from: String, _ to: String, offset: Int?) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let offset, (0...100_000).contains(offset), offset.isMultiple(of: Self.size),
              from.utf8.count == 10, to.utf8.count == 10,
              let start = formatter.date(from: from), let last = formatter.date(from: to),
              formatter.string(from: start) == from, formatter.string(from: last) == to,
              last >= start, last.timeIntervalSince(start) <= 365 * 86400 else { throw AppleFailure.invalid }
        self.start = start
        end = last.addingTimeInterval(86400)
        self.offset = offset
    }
}

enum PhotosSource: String, Sendable { case photos, file, album }
enum PhotosMode: String, Sendable { case preview, classify }

struct PhotosSelection: Sendable {
    let id: UUID
    let version: UUID
}

enum PhotosOperation: Sendable {
    case pick(PhotosSource), list(PhotosPage), createAlbum(String)
    case get(PhotosSelection, PhotosMode), export(PhotosSelection, String)
    case save(PhotosSelection), add(PhotosSelection), remove(PhotosSelection)

    init(_ call: AppleInvocation) throws {
        guard call.profile == "apple.photos", call.caller == "view", !call.authorization,
              let route = AppleRoute.resolve(profile: call.profile, operation: call.operation),
              route.callers.contains(call.caller), route.accepts(input: call.input),
              route.requiresApproval == call.mutation, !call.mutation || call.approver != nil,
              let input = call.input.objectValue else { throw AppleFailure.unauthorized }
        func keys(_ expected: String...) throws {
            guard Set(expected) == Set(input.keys) else { throw AppleFailure.invalid }
        }
        func text(_ key: String) throws -> String {
            guard let value = input[key]?.stringValue, (1...96).contains(value.utf8.count),
                  value.rangeOfCharacter(from: .controlCharacters) == nil,
                  !value.unicodeScalars.contains(where: { $0.properties.isBidiControl }),
                  value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            else { throw AppleFailure.invalid }
            return value
        }
        func reference() throws -> PhotosSelection {
            guard let id = UUID(uuidString: try text("id")), let version = UUID(uuidString: try text("version"))
            else { throw AppleFailure.invalid }
            return .init(id: id, version: version)
        }
        switch call.operation {
        case "pick":
            try keys("source")
            guard let source = PhotosSource(rawValue: try text("source")), source != .album else { throw AppleFailure.invalid }
            self = .pick(source)
        case "list":
            try keys("from", "to", "offset")
            self = .list(try PhotosPage(text("from"), text("to"), offset: input["offset"]?.intValue))
        case "get":
            try keys("id", "version", "mode")
            guard let mode = PhotosMode(rawValue: try text("mode")) else { throw AppleFailure.invalid }
            self = .get(try reference(), mode)
        case "createalbum":
            try keys("name")
            self = .createAlbum(try text("name"))
        case "export":
            try keys("id", "version", "name")
            let name = try text("name")
            guard FileAction.leaf(name), !name.hasPrefix("."), name.lowercased().hasSuffix(".jpg")
            else { throw AppleFailure.invalid }
            guard (try? ComponentFilePin.validate(name)) != nil else { throw AppleFailure.invalid }
            self = .export(try reference(), name)
        case "import", "addtoalbum", "removefromalbum":
            try keys("id", "version")
            let ref = try reference()
            self = call.operation == "import" ? .save(ref) : (call.operation == "addtoalbum" ? .add(ref) : .remove(ref))
        default: throw AppleFailure.invalid
        }
    }
}

struct PhotosAsset: Equatable, Sendable {
    let identifier: String
    let modified: Date
    let date: Date
    let width: Int
    let height: Int
}

/// Scoped to the actual initiating device and exact project even when the
/// resource grant itself is area-wide. A one-shot selection isn't a bookmark.
struct PhotosTicket: Sendable {
    let id = UUID()
    let version = UUID()
    let expires = Date().addingTimeInterval(300)
    let grant: AppleFileGrant
    let origin: UUID
    let project: UUID?
    let source: PhotosSource
    let asset: PhotosAsset?
    let image: PhotosImage?

    func resolve(_ ref: PhotosSelection, grant: PhotosGrant, call: AppleInvocation, now: Date = .now) throws {
        guard grant.permits(call), self.grant == grant.grant, call.origin == origin, call.project == project,
              ref.id == id, ref.version == version, expires > now else { throw AppleFailure.conflict }
    }

    /// A separate approval or a slow file coordinator cannot extend a selection.
    func limiting(_ request: AppleServiceRequest) -> AppleServiceRequest {
        .init(invocation: request.invocation, expires: min(expires, request.expires)) {
            try await request.check()
        }
    }

    func output(status: String, vision: Bool, extra: [String: ComponentJSON] = [:]) -> ComponentJSON {
        var result = extra
        result["id"] = .string(id.uuidString)
        result["version"] = .string(version.uuidString)
        result["source"] = .string(source.rawValue)
        result["width"] = .number(Double(asset?.width ?? image?.width ?? 0))
        result["height"] = .number(Double(asset?.height ?? image?.height ?? 0))
        result["status"] = .string(status)
        result["vision"] = .bool(vision)
        if let date = asset?.date { result["date"] = .string(date.ISO8601Format()) }
        return .object(result)
    }
}
