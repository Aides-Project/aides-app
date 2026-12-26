import Foundation

/// Only fixed field names and reasons cross the model feedback boundary.
public struct CanvasValidationError: Error, LocalizedError, Equatable, Sendable {
    public let field, reason: String
    public var errorDescription: String? { "\(field): \(reason)" }

    fileprivate init(_ field: String, _ reason: String) {
        self.field = field
        self.reason = reason
    }
}

public enum CanvasLimits {
    public static let sourceBytes = 512 * 1024
    public static let inputBytes = 2 * 1024 * 1024
    public static let stateBytes = 128 * 1024
    public static let outputBytes = 1024 * 1024
    public static let invocationBytes = 3 * 1024 * 1024
    public static let documentBytes = 4 * 1024 * 1024
    public static let controlCount = 64
    public static let maxSequence = 9_007_199_254_740_991
}

private typealias Invalid = CanvasValidationError

private enum CanvasWire {
    static func read(_ data: Data, _ field: String, bytes: Int) throws -> ComponentJSON {
        guard data.count <= bytes else { throw Invalid(field, "byte limit") }
        // Cap compact arrays of tiny values before materializing JSON objects.
        var quoted = false, escaped = false, separators = 0
        for byte in data {
            if escaped { escaped = false }
            else if quoted && byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted && (byte == 44 || byte == 91 || byte == 123) {
                separators += 1
                guard separators <= 400_000 else { throw Invalid(field, "node limit") }
            }
        }
        guard let object = try? ComponentJSONDocument.decode(data, path: field, maxDepth: 24) else {
            throw Invalid(field, "invalid or duplicate JSON field")
        }
        return object
    }

    static func encode(_ item: some Encodable, _ field: String, bytes: Int) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        guard let data = try? encoder.encode(item), data.count <= bytes else { throw Invalid(field, "byte limit or invalid encoding") }
        return data
    }

    static func fields(_ value: ComponentJSON, _ field: String, allowed: Set<String>) throws {
        guard let object = value.objectValue, object.keys.allSatisfy(allowed.contains) else {
            throw Invalid(field, "expected object with supported fields")
        }
    }

    static func text(_ value: String, _ field: String, bytes: Int) throws {
        guard value.utf8.count <= bytes, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.utf8.contains(0) else { throw Invalid(field, "empty, invalid or too long") }
    }

    static func identifier(_ name: String) -> Bool {
        func letter(_ c: UInt8) -> Bool { (65...90).contains(c) || (97...122).contains(c) }
        guard let first = name.utf8.first, letter(first), name.utf8.count <= 64,
              !reserved.contains(name) else { return false }
        return name.utf8.allSatisfy { letter($0) || (48...57).contains($0) || $0 == 95 }
    }

    static let reserved: Set<String> = ["__proto__", "prototype", "constructor"]
    // Defense in depth for the host projection. It must separately select the
    // allowed columns and verify provenance; renamed secrets cannot be inferred.
    static let protectedFields: Set<String> = [
        "password", "secret", "credential", "credentials", "accesstoken", "refreshtoken", "apikey",
        "authorization", "cookie", "bookmark", "filepath", "devicepath", "privatekey", "token",
        "workspaceid", "deviceid", "bindingid", "installationid", "sessionid", "artifactid"
    ]

    static func object(_ value: ComponentJSON, _ field: String, bytes: Int, nodes: Int, depth: Int,
                       restricted: Bool = true) throws {
        guard value.objectValue != nil else { throw Invalid(field, "expected object") }
        var left = nodes
        func visit(_ item: ComponentJSON, _ level: Int) throws {
            left -= 1
            guard left >= 0, level <= depth else { throw Invalid(field, "node or depth limit") }
            switch item {
            case .number(let n):
                guard n.isFinite else { throw Invalid(field, "non-finite number") }
            case .string(let s):
                guard s.utf8.count <= 65_536, !s.utf8.contains(0) else { throw Invalid(field, "invalid string") }
                if restricted && isLocalPath(s) { throw Invalid(field, "local reference") }
            case .object(let object):
                for (key, child) in object {
                    guard !key.isEmpty, key.utf8.count <= 128, !reserved.contains(key),
                          !key.utf8.contains(0) else { throw Invalid(field, "invalid key") }
                    if restricted {
                        let normalized = key.lowercased().filter { $0.isLetter || $0.isNumber }
                        guard !protectedFields.contains(normalized), !isLocalPath(key) else {
                            throw Invalid(field, "protected field")
                        }
                    }
                    try visit(child, level + 1)
                }
            case .array(let array):
                for child in array { try visit(child, level + 1) }
            case .bool, .null: break
            }
        }
        try visit(value, 0)
        _ = try encode(value, field, bytes: bytes)
    }

    static func isLocalPath(_ string: String) -> Bool {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.hasPrefix("/") || s.hasPrefix("~/") || s.hasPrefix("../") || s.prefix(5).lowercased() == "file:"
    }

    static func state(_ state: ComponentJSON) throws {
        try object(state, "state", bytes: CanvasLimits.stateBytes, nodes: 12_000, depth: 12)
    }

    static func input(_ input: ComponentJSON) throws {
        try object(input, "input", bytes: CanvasLimits.inputBytes, nodes: 64_000, depth: 16)
    }

    static func graphics(_ drawing: ComponentJSON?, _ scene: ComponentJSON?) throws {
        for (field, item) in [("drawing", drawing), ("scene", scene)] {
            if let item {
                try object(item, field, bytes: CanvasLimits.outputBytes, nodes: 48_000, depth: 18, restricted: false)
            }
        }
    }
}

extension CanvasControl {
    fileprivate func validate() throws {
        guard CanvasWire.identifier(id) else { throw Invalid("controls.id", "invalid identifier") }
        try CanvasWire.text(label, "controls.label", bytes: 256)
        switch kind {
        case .slider, .number:
            guard let min, let max, min.isFinite, max.isFinite, min < max,
                  (max - min).isFinite, options == nil else { throw Invalid("controls", "invalid numeric bounds") }
            if let step {
                guard step.isFinite, step > 0, step <= max - min, min + step > min, max - step < max,
                      (max - min) / step <= 1_000_000_000 else { throw Invalid("controls.step", "invalid step") }
            }
        case .select, .tabs:
            guard min == nil, max == nil, step == nil, let options, (1...128).contains(options.count),
                  Set(options).count == options.count else { throw Invalid("controls.options", "invalid choices") }
            for option in options { try CanvasWire.text(option, "controls.options", bytes: 256) }
        case .button, .toggle:
            guard min == nil, max == nil, step == nil, options == nil else { throw Invalid("controls", "unexpected constraints") }
        }
    }

    fileprivate func accepts(_ value: ComponentJSON) -> Bool {
        switch kind {
        case .slider, .number:
            guard case .number(let n) = value, n.isFinite, let min, let max, n >= min, n <= max else { return false }
            guard let step else { return true }
            let count = (n - min) / step
            return abs(count - count.rounded()) <= Swift.max(1e-9, count.ulp * 8)
        case .select, .tabs:
            guard let choice = value.stringValue else { return false }
            return options?.contains(choice) == true
        case .button: return value == .bool(true)
        case .toggle: return value.boolValue != nil
        }
    }
}

extension CanvasWork {
    /// Parse untrusted model bytes. A proposal is inert until validate(validators:)
    /// and host authorization have both succeeded.
    public static func decode(_ data: Data) throws -> Self {
        try proposal(CanvasWire.read(data, "work", bytes: CanvasLimits.inputBytes))
    }

    public static func proposal(_ value: ComponentJSON) throws -> Self {
        try CanvasWire.fields(value, "work", allowed: [
            "version", "title", "purpose", "summary", "interaction", "controls", "initialState",
            "script", "html", "css", "svg", "drawing", "scene"
        ])
        guard value["version"]?.intValue == 1 else { throw Invalid("version", "unsupported protocol") }
        guard let controls = value["controls"]?.arrayValue, controls.count <= CanvasLimits.controlCount else {
            throw Invalid("controls", "missing or too many controls")
        }
        for control in controls {
            try CanvasWire.fields(control, "controls", allowed: ["id", "kind", "label", "min", "max", "step", "options"])
        }
        guard let state = value["initialState"] else { throw Invalid("initialState", "missing state") }
        try CanvasWire.state(state)
        try CanvasWire.graphics(value["drawing"], value["scene"])
        let data = try CanvasWire.encode(value, "work", bytes: CanvasLimits.inputBytes)
        guard let work = try? JSONDecoder().decode(Self.self, from: data) else { throw Invalid("work", "invalid field type") }
        try work.validateStructure()
        return work
    }

    fileprivate func validateStructure() throws {
        guard version == 1 else { throw Invalid("version", "unsupported protocol") }
        try CanvasWire.text(title, "title", bytes: 256)
        try CanvasWire.text(purpose, "purpose", bytes: 1024)
        try CanvasWire.text(summary, "summary", bytes: 4096)
        try CanvasWire.text(interaction, "interaction", bytes: 2048)
        var remaining = CanvasLimits.sourceBytes
        for (field, source) in [("script", Optional(script)), ("html", html), ("css", css), ("svg", svg)] {
            if let source {
                try CanvasWire.text(source, field, bytes: remaining)
                remaining -= source.utf8.count
            }
        }
        guard css == nil || html != nil else { throw Invalid("css", "requires html") }
        guard controls.count <= CanvasLimits.controlCount, Set(controls.map(\.id)).count == controls.count else {
            throw Invalid("controls", "too many or duplicate identifiers")
        }
        for control in controls { try control.validate() }
        try validateState(initialState)
        try CanvasWire.graphics(drawing, scene)
        _ = try CanvasWire.encode(CanvasFrame(state: initialState, drawing: drawing, scene: scene),
                                  "preview", bytes: CanvasLimits.outputBytes)
        _ = try CanvasWire.encode(self, "work", bytes: CanvasLimits.inputBytes)
    }

    public func validateState(_ state: ComponentJSON) throws {
        try CanvasWire.state(state)
        for control in controls where control.kind != .button {
            guard let value = state[control.id], control.accepts(value) else { throw Invalid("state", "missing or invalid control value") }
        }
    }

    public func validate(event: CanvasEvent, after sequence: Int) throws {
        guard sequence >= 0, event.sequence > sequence, event.sequence <= CanvasLimits.maxSequence else {
            throw Invalid("event.sequence", "stale or invalid sequence")
        }
        guard let control = controls.first(where: { $0.id == event.id }), control.accepts(event.value) else {
            throw Invalid("event.value", "unknown control or invalid value")
        }
    }

    public func validate(validators: CanvasValidators = .init()) throws {
        try validateStructure()
        if html != nil || svg != nil {
            guard let layout = validators.layout else { throw Invalid("layout", "unsupported format") }
            do { try layout(self) } catch { throw Invalid("layout", "invalid markup or style") }
        }
        try validators.checkGraphics(drawing, scene)
    }
}

private extension CanvasValidators {
    func checkGraphics(_ drawing: ComponentJSON?, _ scene: ComponentJSON?) throws {
        for (field, item, parser) in [("drawing", drawing, self.drawing), ("scene", scene, self.scene)] {
            guard let item else { continue }
            guard let parser else { throw Invalid(field, "unsupported format") }
            do { try parser(item) } catch { throw Invalid(field, "invalid graphics") }
        }
    }
}

extension CanvasDocument {
    public static func decode(_ data: Data, validators: CanvasValidators = .init()) throws -> Self {
        let value = try CanvasWire.read(data, "document", bytes: CanvasLimits.documentBytes)
        try CanvasWire.fields(value, "document", allowed: ["manifest", "work", "snapshot", "savedState"])
        guard let proposal = value["work"], let snapshot = value["snapshot"] else {
            throw Invalid("document", "missing work or snapshot")
        }
        let work = try CanvasWork.proposal(proposal)
        try CanvasWire.fields(snapshot, "snapshot", allowed: ["basis", "scope", "capturedAt", "input"])
        let encoded = try CanvasWire.encode(snapshot, "snapshot", bytes: CanvasLimits.documentBytes)
        let decoder = snapshot["capturedAt"]?.stringValue == nil ? JSONDecoder() : AppJSON.decoder()
        guard let decoded = try? decoder.decode(CanvasSnapshot.self, from: encoded) else {
            throw Invalid("snapshot", "invalid metadata")
        }
        let document = Self(work: work, snapshot: decoded, savedState: value["savedState"])
        guard let expected = try? ComponentJSON.encoding(document.manifest), value["manifest"] == expected else {
            throw Invalid("manifest", "missing or incompatible runtime")
        }
        try document.validate(validators: validators)
        return document
    }

    public func encoded(validators: CanvasValidators = .init()) throws -> Data {
        try validate(validators: validators)
        return try CanvasWire.encode(self, "document", bytes: CanvasLimits.documentBytes)
    }

    public func validate(validators: CanvasValidators = .init()) throws {
        guard manifest == CanvasManifest(work: work, snapshot: snapshot),
              work.scene == nil || manifest.dependencies["three"] != nil else {
            throw Invalid("manifest", "incompatible runtime")
        }
        try work.validate(validators: validators)
        try CanvasWire.text(snapshot.scope, "snapshot.scope", bytes: 1024)
        guard !CanvasWire.isLocalPath(snapshot.scope),
              (-62_135_596_800..<253_402_300_800).contains(snapshot.capturedAt.timeIntervalSince1970) else {
            throw Invalid("snapshot", "invalid scope or time")
        }
        if let savedState { try work.validateState(savedState) }
        // Check that even an otherwise valid artifact fits the runner envelope.
        _ = try invocation().encoded()
        _ = try CanvasWire.encode(self, "document", bytes: CanvasLimits.documentBytes)
    }

    /// Use only after validating this immutable document and checking live host
    /// authorization. The caller supplies its own accepted state and watermark.
    public func invocation(state: ComponentJSON? = nil, event: CanvasEvent? = nil, after sequence: Int = 0) throws -> CanvasInvocation {
        let current = state ?? savedState ?? work.initialState
        try work.validateState(current)
        try CanvasWire.input(snapshot.input)
        if let event { try work.validate(event: event, after: sequence) }
        else if sequence != 0 { throw Invalid("event", "missing event") }
        return CanvasInvocation(script: work.script, input: snapshot.input, state: current, event: event)
    }
}

extension CanvasInvocation {
    public func encoded() throws -> Data {
        try CanvasWire.text(script, "script", bytes: CanvasLimits.sourceBytes)
        try CanvasWire.input(input)
        try CanvasWire.state(state)
        if let event {
            guard CanvasWire.identifier(event.id), (1...CanvasLimits.maxSequence).contains(event.sequence) else {
                throw Invalid("event", "invalid identifier or sequence")
            }
            switch event.value {
            case .number(let n) where n.isFinite: break
            case .bool: break
            case .string(let s): try CanvasWire.text(s, "event.value", bytes: 256)
            default: throw Invalid("event.value", "invalid scalar")
            }
        }
        return try CanvasWire.encode(self, "invocation", bytes: CanvasLimits.invocationBytes)
    }
}

extension CanvasFrame {
    public static func decode(_ data: Data) throws -> Self {
        let value = try CanvasWire.read(data, "frame", bytes: CanvasLimits.outputBytes)
        try CanvasWire.fields(value, "frame", allowed: ["state", "drawing", "scene"])
        guard let state = value["state"] else { throw Invalid("state", "missing state") }
        try CanvasWire.state(state)
        try CanvasWire.graphics(value["drawing"], value["scene"])
        return Self(state: state, drawing: value["drawing"], scene: value["scene"])
    }

    /// A response can update data in declared renderers only. No markup,
    /// capabilities, controls, remapped event handlers or native instructions.
    public func validate(for work: CanvasWork, validators: CanvasValidators = .init()) throws {
        guard drawing == nil || work.drawing != nil, scene == nil || work.scene != nil else {
            throw Invalid("frame", "undeclared renderer")
        }
        try work.validateState(state)
        try CanvasWire.graphics(drawing, scene)
        _ = try CanvasWire.encode(self, "frame", bytes: CanvasLimits.outputBytes)
        try validators.checkGraphics(drawing, scene)
    }
}
