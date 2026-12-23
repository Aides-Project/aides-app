import AidesCore
import CryptoKit
import Foundation

/// CLI rows stay on the execution Mac. Never use a displayed name as a run target.
struct ShortcutIdentity: Equatable, Sendable {
    let id: UUID
    let name: String

    static func safeLabel(_ value: String, limit: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= limit &&
        value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
        value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil &&
        !value.contains("://") && !value.hasPrefix("/") && !value.hasPrefix("~/") &&
        !value.lowercased().hasPrefix("file:")
    }

    static let listLimit = 512 * 1024

    static func parse(_ data: Data) throws -> [Self] {
        guard data.count <= listLimit else { throw AppleFailure.tooLarge }
        guard var text = String(data: data, encoding: .utf8) else { throw AppleFailure.invalid }
        if text.hasSuffix("\n") { text.removeLast() }
        if text.isEmpty { return [] }
        var seen = Set<UUID>()
        var entries = [Self]()
        for row in text.split(separator: "\n", omittingEmptySubsequences: false) {
            guard row.hasSuffix(")"), row.dropLast(37).hasSuffix(" ("),
                  let id = UUID(uuidString: String(row.dropLast().suffix(36))),
                  seen.insert(id).inserted else { throw AppleFailure.conflict }
            let name = String(row.dropLast(39))
            guard !name.isEmpty, name.rangeOfCharacter(from: .newlines) == nil else { throw AppleFailure.invalid }
            entries.append(Self(id: id, name: name))
        }
        // run accepts both names and identifiers. A UUID-shaped name must
        // never shadow another workflow's ID. view requires a unique name.
        let collisions = Set(entries.compactMap {
            UUID(uuidString: $0.name.trimmingCharacters(in: .whitespacesAndNewlines))
        })
        let byTitle = Dictionary(grouping: entries, by: { $0.name.lowercased() })
        return entries.filter {
            !collisions.contains($0.id) && byTitle[$0.name.lowercased()]?.count == 1 &&
            safeLabel($0.name, limit: 96) && !$0.name.hasPrefix("-") && UUID(uuidString: $0.name) == nil
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name.utf8.elementsEqual(rhs.name.utf8)
    }
}

enum ShortcutInput: String, Sendable, CaseIterable { case none, text, file }
enum ShortcutOutput: String, Sendable, CaseIterable { case none, text }

struct ShortcutScope: Sendable, Equatable {
    let input: ShortcutInput
    let output: ShortcutOutput
    let purpose: String
    let actions: Set<String>
    static let allowed = Set(["inspect", "run"])

    /// The reference contains only the agreed I/O contract and a scope-bound
    /// digest. The selected UUID and the rest of the list never leave this Mac.
    func reference(for item: ShortcutIdentity, version: String, call: AppleInvocation) throws -> String {
        guard !actions.isEmpty, actions.isSubset(of: Self.allowed),
              ShortcutIdentity.safeLabel(purpose, limit: 64),
              ShortcutIdentity.safeLabel(item.name, limit: 96) else { throw AppleFailure.invalid }
        let mask = actions == Self.allowed ? "both" : actions.contains("run") ? "run" : "inspect"
        let encoded = Data(purpose.utf8).base64EncodedString()
        let prefix = ["sc1", mask, input.rawValue, output.rawValue, encoded].joined(separator: ".")
        let scope = [call.workspace, call.area, call.target, call.installation, call.binding, call.generation]
        var hash = SHA256()
        for value in scope.map(\.uuidString) + [call.component, call.profile, version, prefix, item.id.uuidString, item.name] {
            hash.update(data: Data("\(value.utf8.count):\(value)".utf8))
        }
        return prefix + "." + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func decode(_ call: AppleInvocation) throws -> Self {
        let fields = call.resource.components(separatedBy: ".")
        guard call.resource.utf8.count <= 1024, fields.count == 6, fields[0] == "sc1",
              ["inspect", "run", "both"].contains(fields[1]),
              let input = ShortcutInput(rawValue: fields[2]), let output = ShortcutOutput(rawValue: fields[3]),
              let bytes = Data(base64Encoded: fields[4]), let purpose = String(data: bytes, encoding: .utf8),
              ShortcutIdentity.safeLabel(purpose, limit: 64), fields[5].count == 64 else { throw AppleFailure.revoked }
        let actions = fields[1] == "both" ? allowed : [fields[1]]
        guard actions.contains(call.operation) else { throw AppleFailure.unauthorized }
        return Self(input: input, output: output, purpose: purpose, actions: actions)
    }

    func resolve(in items: [ShortcutIdentity], version: String, call: AppleInvocation) throws -> ShortcutIdentity {
        guard let item = try items.first(where: { try reference(for: $0, version: version, call: call) == call.resource })
        else { throw AppleFailure.conflict }
        return item
    }

    func inspect(_ item: ShortcutIdentity, version: String) -> ComponentJSON {
        .object(["name": .string(item.name), "purpose": .string(purpose), "inputType": .string(input.rawValue),
                 "outputType": .string(output.rawValue), "applicationVersion": .string(version), "stepsVerified": .bool(false)])
    }

    static let outputLimit = 32 * 1024
    static let fileLimit = 128 * 1024

    static func validText(_ value: String) -> Bool {
        value.rangeOfCharacter(from: .controlCharacters.subtracting(CharacterSet(charactersIn: "\t\r\n"))) == nil
    }

    func textInput(_ call: AppleInvocation) throws -> Data? {
        guard !call.authorization, call.profile == "apple.shortcuts", call.caller == "view",
              let fields = call.input.objectValue else { throw AppleFailure.invalid }
        if call.operation == "inspect" {
            guard !call.mutation, fields.isEmpty else { throw AppleFailure.invalid }
            return nil
        }
        guard call.operation == "run", call.mutation, call.approver != nil else { throw AppleFailure.unauthorized }
        guard fields.isEmpty || (fields.count == 1 && fields["text"]?.stringValue != nil)
        else { throw AppleFailure.invalid }
        let text = fields["text"]?.stringValue ?? ""
        guard text.utf8.count <= 4096 else { throw AppleFailure.tooLarge }
        guard (input == .text) == !text.isEmpty, Self.validText(text) else { throw AppleFailure.invalid }
        return input == .text ? Data(text.utf8) : nil
    }

    func result(_ bytes: Data) throws -> ComponentJSON {
        guard bytes.count <= Self.outputLimit, let text = String(data: bytes, encoding: .utf8),
              Self.validText(text), output == .text || bytes.isEmpty else { throw AppleFailure.unknown }
        return .object(["status": .string("completed"), "outputType": .string(output.rawValue),
                        "text": .string(text), "stepsVerified": .bool(false)])
    }
}
