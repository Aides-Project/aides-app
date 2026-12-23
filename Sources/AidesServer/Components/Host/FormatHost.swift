import AidesCore
import Foundation

/// Immutable host registrations. A connector can select a known profile, never a binary.
struct FormatRegistration: Sendable {
    enum Engine: String { case native = "AidesFormatRunner", office = "AidesOffice" }
    let id: String
    let engine: Engine
    let extensions: [String]
    let actions: [String]
    let enabled: Bool
    var fileLimit = 16
    var byteLimit = FormatRegistration.maxBytes

    static let all: [Self] = [.text, .docx, .xlsx, .pptx, .pdf, .data]
    static let maxBytes = FilePreviewSupport.renderedLimit

    func executable(in directory: URL) throws -> String {
        let url = directory.resolvingSymlinksInPath().appendingPathComponent(engine.rawValue)
        guard enabled, url.resolvingSymlinksInPath().path == url.path,
              FileManager.default.isExecutableFile(atPath: url.path) else { throw ComponentAdapterError.unavailable }
        return url.path
    }

    func describe(target: UUID, directory: URL) -> CJ {
        .object(["profile":.string(id), "version":.int(1), "target":.id(target),
                 "available":.bool((try? executable(in:directory)) != nil),
                 "extensions":.array(extensions.map(CJ.string)), "maxFiles":.int(fileLimit),
                 "maxInputBytes":.int(byteLimit), "maxOutputBytes":.int(byteLimit),
                 "maxProjectionBytes":.int(960 << 10),
                 "operations":.array(actions.map { action in
                     .object(["action":.string(action), "input":.string("handles"),
                              "output":.string(action == "inspect" ? "result" : "result+staged")])
                 })])
    }
}

struct FormatInvocation: Sendable {
    let registration: FormatRegistration
    let action: String
    let handles: [String]
    let hasSource: Bool
    let params: CJ
    let name: String?
    let extensionName: String?
    let discovery: Bool

    // A host-pinned snapshot. No component-visible handle exists for it.
    init(metric: ComponentCellMetric) {
        registration = .xlsx
        action = "inspect"
        handles = []
        hasSource = true
        params = .object(["sheet":.string(metric.sheet), "range":.string(metric.cell)])
        name = nil
        extensionName = nil
        discovery = false
    }

    // Internal rasterizer only. Deliberately absent from connector profiles.
    init(previewHandle: String, type: String, page: Int) {
        registration = .init(id:"preview", engine:.native, extensions:[], actions:["inspect"], enabled:true)
        action = "inspect"
        handles = [previewHandle]
        hasSource = true
        params = .object(["type":.string(type), "page":.int(page)])
        name = nil
        extensionName = nil
        discovery = false
    }

    init(profile: String?, action: String, input: CJ) throws {
        guard let registration = FormatRegistration.all.first(where: { $0.id == profile }) else {
            throw ComponentAdapterError.unavailable
        }
        guard let object = input.objectValue,
              Set(object.keys).isSubset(of: ["resource","handle","attachments","name","params"]),
              let params = (input["params"] ?? .object([:])).objectValue,
              let attachments = (input["attachments"] ?? .array([])).arrayValue,
              try JSONEncoder().encode(input).count <= 512 << 10 else { throw ComponentAdapterError.invalid }
        self.registration = registration
        self.action = action
        self.params = .object(params)
        hasSource = input["handle"] != nil
        let tokens = (input["handle"].map { [$0] } ?? []) + attachments
        guard tokens.count <= registration.fileLimit else { throw ComponentAdapterError.limit }
        handles = try tokens.map {
            guard let value = $0.stringValue, value.utf8.count == 64 else { throw ComponentAdapterError.denied }
            return value
        }
        discovery = action == "inspect" && params == ["discover":.bool(true)] && handles.isEmpty
        guard discovery || (registration.enabled && registration.actions.contains(action)) else {
            throw ComponentAdapterError.unavailable
        }
        if action == "inspect" {
            guard input["name"] == nil else { throw ComponentAdapterError.invalid }
            name = nil
            extensionName = nil
        } else {
            guard let value = input["name"]?.stringValue, (try? ComponentFilePin.validate(value)) != nil
            else { throw ComponentAdapterError.invalid }
            let ext = (value as NSString).pathExtension.lowercased()
            guard (action == "render" ? ["pdf"] : registration.extensions).contains(ext) else {
                throw ComponentAdapterError.invalid
            }
            name = value
            extensionName = ext
        }
    }

    struct Output: Sendable {
        let result: CJ
        let bytes: Data
    }

    func run(_ files: [Data], directory: URL, timeout: Duration = .seconds(15),
             check: @escaping @Sendable () async throws -> Void) async throws -> Output {
        guard !discovery, files.count == (hasSource && handles.isEmpty ? 1 : handles.count),
              files.reduce(0, { $0 + $1.count }) <= registration.byteLimit else { throw ComponentAdapterError.limit }
        let metadata = CJ.object(["profile":.string(registration.id), "action":.string(action),
            "hasSource":.bool(hasSource), "params":params, "extensionName":extensionName.map(CJ.string) ?? .null,
            "sizes":.array(files.map { .int($0.count) })])
        let header = try JSONEncoder().encode(metadata)
        guard header.count <= 514 << 10,
              (try? ComponentJSONDocument.decode(header, path:"format", maxDepth:34)) != nil
        else { throw ComponentAdapterError.limit }
        try await check()
        let deadline = ContinuousClock.now + timeout
        let child = try ComponentProcess(program: registration.executable(in: directory),
                                         timeout: timeout, formatWorker: true)
        defer { child.finish() }
        return try await withThrowingTaskGroup(of: Output.self) { group in
            group.addTask {
                try await withTaskCancellationHandler {
                    var size = UInt32(header.count).bigEndian
                    try await child.writeBytes(withUnsafeBytes(of: &size) { Data($0) } + header)
                    for file in files { try await child.writeBytes(file) }
                    let data = try await child.receive(line:false, limit:33 << 20)
                    guard try await child.wait() == 0 else { throw ComponentAdapterError.failed }
                    guard ContinuousClock.now < deadline else { throw ComponentAdapterError.limit }
                    try await check()
                    return try decode(data)
                } onCancel: { child.finish() }
            }
            group.addTask {
                while true {
                    try await Task.sleep(for:.milliseconds(100))
                    try await check()
                }
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw ComponentAdapterError.failed }
            return value
        }
    }

    func decode(_ data: Data) throws -> Output {
        let length = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length <= 960 << 10, data.count >= 4 + length,
              let response = try? ComponentJSONDocument.decode(Data(data.dropFirst(4).prefix(length)),
                                                               path:"format", maxDepth:34)
        else { throw ComponentAdapterError.invalid }
        if let error = response["error"]?.stringValue {
            switch error {
            case "invalid": throw ComponentAdapterError.invalid
            case "denied": throw ComponentAdapterError.denied
            case "limit": throw ComponentAdapterError.limit
            case "unavailable": throw ComponentAdapterError.unavailable
            default: throw ComponentAdapterError.failed
            }
        }
        let size = data.count - 4 - length
        guard response.objectValue?.count == 2, let result = response["result"], result.objectValue != nil,
              response["size"]?.intValue == size, size <= registration.byteLimit,
              (size == 0) == (action == "inspect") else { throw ComponentAdapterError.invalid }
        return Output(result: result, bytes: Data(data.suffix(size)))
    }
}

actor FormatCapacity {
    static let shared = FormatCapacity()
    private var count = 0
    func withSlot(_ body: @Sendable () async throws -> CJ) async throws -> CJ {
        guard count < 2 else { throw ComponentAdapterError.limit }
        count += 1
        defer { count -= 1 }
        return try await body()
    }
}

/// View projections belong to the host, never to the format worker. A page
/// cannot turn a row, a picker value or a model argument into a field path.
struct FormatViewProjection {
    let input: CJ
    private let itemsKey: String?
    private let aliases: Set<String>

    init(caller: String, operation: CJ, input: CJ) throws {
        let fields = operation["output"]?["properties"]?.objectValue ?? [:]
        let nested = fields["result"]?["properties"]?.objectValue ?? [:]
        let reserved: Set<String> = ["file", "result"]
        aliases = caller == "view" ? Set(fields.keys).subtracting(reserved) : []
        guard var params = input["params"]?.objectValue,
              let selector = params.removeValue(forKey: "itemsKey") else {
            self.input = input
            itemsKey = nil
            return
        }
        let spec = operation["input"]?["properties"]?["params"]?["properties"]?["itemsKey"]
        guard caller == "view", var object = input.objectValue,
              let key = selector.stringValue, key.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_-]{0,63}/) != nil,
              !reserved.contains(key), spec?["enum"] == .array([selector]),
              fields["items"]?["type"] == .string("array"),
              nested[key]?["type"] == .string("array") else { throw ComponentAdapterError.invalid }
        itemsKey = key
        object["params"] = .object(params)
        self.input = .object(object)
    }

    /// executeHost also validates the complete object against the output schema
    /// and enforces the one MiB response budget after aliases are included.
    func output(_ result: CJ) throws -> [String: CJ] {
        var values = ["result": result]
        for alias in aliases {
            let key = alias == "items" ? itemsKey ?? alias : alias
            if alias == "items" && itemsKey != nil {
                guard let rows = result[key]?.arrayValue else { throw ComponentAdapterError.invalid }
                guard rows.count <= 10_000 else { throw ComponentAdapterError.limit }
            }
            values[alias] = result[key]
        }
        return values
    }
}

enum FormatHost {
    #if DEBUG
    // SwiftPM's main executable is the test helper, outside the build products.
    // Scope worker discovery to one test task without replacing the host or its approval checks.
    @TaskLocal static var testDirectory: URL?
    #endif

    static func execute(_ request: HostRequest) async throws -> CJ {
        guard request.capability == "format", let server = Bundle.main.executableURL else {
            throw ComponentAdapterError.denied
        }
        #if DEBUG
        if let testDirectory { return try await execute(request, directory: testDirectory) }
        #endif
        let directory = server.resolvingSymlinksInPath().deletingLastPathComponent()
        return try await execute(request, directory: directory)
    }

    static func execute(_ request: HostRequest, directory: URL, capacity: FormatCapacity = .shared) async throws -> CJ {
        if request.caller == "widget" {
            return try await WorkbookMetric.execute(request, directory: directory)
        }
        let scope = try await HostFiles.scope(request)
        let projection = try FormatViewProjection(caller:request.caller, operation:request.operation, input:request.input)
        let job = try FormatInvocation(profile:request.profile, action:request.action, input:projection.input)
        if job.discovery {
            return .object(["result":job.registration.describe(target:scope.target, directory:directory)])
        }
        return try await capacity.withSlot {
            var inputs = [Data]()
            var remaining = job.registration.byteLimit
            for token in job.handles {
                let file = try await HostFiles.read(request, handle:token, limit:remaining)
                remaining -= file.count
                inputs.append(file)
            }
            let answer = try await job.run(inputs, directory:directory, check:request.check)
            // Recheck file identity as well as the binding after the worker exits.
            for token in job.handles {
                _ = try await HostFiles.stream(request, handle:token, limit:0, range:0..<0) { _ in }
            }
            try await request.check()
            var result = try projection.output(answer.result)
            if let name = job.name {
                result["file"] = try await HostFiles.stage(request, name:name, bytes:answer.bytes)
            }
            try await request.check()
            return .object(result)
        }
    }
}
