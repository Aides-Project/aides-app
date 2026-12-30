import AidesCore
import CryptoKit
import Foundation

/// The registry signs the original UTF-8 payload. No re-encoding or key supplied by
/// the network can influence which bytes or which public key we verify.
struct OfficialCatalog: Sendable {
    // The URL and expected signed schema are selected locally, never by the
    // envelope, a paired client, or a failed fetch. v1 is for legacy verification.
    enum Channel: Int, Codable, Sendable { case v1 = 1, v2 = 2 }
    static let channel = Channel.v2
    static let url = "https://registry.aides.dev/v\(channel.rawValue)/index.json"
    static let ownerID = 368857922
    static let trustedKeys = [
        "aides-registry-2026": "kCjR8wjSNyD4E8KI+aypMH0Xlb+mKs235qofB3L7pu0="
    ]
    static let changed = StorageError("The official catalog selection changed. Refresh the catalog.")
    static let invalid = StorageError("Could not verify the official component catalog.")
    static let clockError = StorageError("The official catalog is expired or the system clock is incorrect.")

    struct Stamp: Codable, Equatable, Sendable {
        let schemaVersion: Channel
        let revision: Int
        let digest: String

        init(schemaVersion: Channel, revision: Int, digest: String) {
            self.schemaVersion = schemaVersion
            self.revision = revision
            self.digest = digest
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            // Only stamps written before channel separation omitted the version.
            schemaVersion = values.contains(.schemaVersion) ? try values.decode(Channel.self, forKey: .schemaVersion) : .v1
            revision = try values.decode(Int.self, forKey: .revision)
            digest = try values.decode(String.self, forKey: .digest)
        }

        func validate(after previous: Stamp?) throws {
            guard let previous else { return }
            guard schemaVersion == previous.schemaVersion, OfficialCatalog.positive(previous.revision),
                  previous.digest.wholeMatch(of: /[a-f0-9]{64}/) != nil,
                  revision > previous.revision || self == previous else { throw OfficialCatalog.changed }
        }
    }

    let stamp: Stamp
    let issuedAt: Date
    let expiresAt: Date
    let entries: [CJ]

    private static func parse(_ bytes: Data) throws -> CJ {
        guard bytes.count <= 5_242_880, !bytes.starts(with: [0xef, 0xbb, 0xbf]),
              String(data: bytes, encoding: .utf8) != nil,
              let object = try? PackageJSON.decode(bytes, path: "registry", maxDepth: 16, unsignedIntegersOnly: true)
        else { throw invalid }
        return object
    }

    /// All official channels authenticate the exact payload bytes. Callers
    /// independently enforce their schema, size, validity and revision chain.
    static func verifiedPayload(_ document: Data, keys: [String:String]) throws -> Data {
        let invalid = Self.invalid
        func base64(_ value: String?) throws -> Data {
            guard let value, let decoded = Data(base64Encoded: value),
                  decoded.base64EncodedString() == value else { throw invalid }
            return decoded
        }
        let envelope = try parse(document)
        guard envelope.objectValue?.count == 3, let id = envelope["keyId"]?.stringValue, PackageContract.validID(id),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: base64(keys[id]))
        else { throw invalid }
        let bytes = try base64(envelope["payload"]?.stringValue)
        let signature = try base64(envelope["signature"]?.stringValue)
        guard signature.count == 64, key.isValidSignature(signature, for: bytes) else { throw invalid }
        return bytes
    }

    init(_ document: Data, keys: [String: String], expected: Channel = Self.channel) throws {
        let invalid = Self.invalid
        let bytes = try Self.verifiedPayload(document, keys: keys)
        let payload = try Self.parse(bytes)
        guard payload.objectValue?.count == 5, payload["schemaVersion"] == .int(expected.rawValue),
              let revision = payload["revision"]?.intValue, Self.positive(revision),
              let items = payload["entries"]?.arrayValue else { throw invalid }
        stamp = Stamp(schemaVersion: expected, revision: revision, digest: LocalImport.digest(bytes))
        let formatter = ISO8601DateFormatter()
        func time(_ field: String) throws -> Date {
            guard let string = payload[field]?.stringValue, string.utf8.count == 20,
                  let date = formatter.date(from: string), formatter.string(from: date) == string
            else { throw invalid }
            return date
        }
        issuedAt = try time("issuedAt")
        expiresAt = try time("expiresAt")
        guard expiresAt > issuedAt, expiresAt.timeIntervalSince(issuedAt) <= 14 * 86_400 else { throw invalid }
        var last = ""
        var ids = Set<Int>()
        for item in items {
            let id = try item.field("id")
            guard last < id, let number = item["repositoryID"]?.intValue, Self.positive(number),
                  ids.insert(number).inserted else { throw invalid }
            try Self.validate(item, id: id, channel: expected)
            last = id
        }
        // Verify and stamp the complete original envelope, including retired
        // entries. Even a still-valid cached index must no longer offer them.
        entries = items.filter { !$0.isRetiredRepository }
    }

    func checkTime(_ now: Date = .now) throws {
        guard now < expiresAt, issuedAt.timeIntervalSince(now) <= 300 else { throw Self.clockError }
    }

    private static func positive(_ n: Int) -> Bool { (1...9_007_199_254_740_991).contains(n) }

    private static func validate(_ item: CJ, id: String, channel: Channel) throws {
        try item.fields("id name description category repository ownerID repositoryID version minAidesVersion filename digest commit size license entries capabilities", id)
        for key in ["name", "license"] where key != "license" || item[key] != nil {
            _ = try item.field(key)
        }
        for field in ["version", "minAidesVersion"] {
            let text = try item.field(field)
            let numbers = try PackageContract.version(text)
            guard numbers.map(String.init).joined(separator: ".") == text,
                  numbers.allSatisfy({ $0 <= 9_007_199_254_740_991 }) else { throw invalid }
        }
        let version = try item.field("version")
        guard PackageContract.validID(id), PackageContract.validID(try item.field("category")),
              item["description"]?.stringValue != nil, item["repository"] == .string("Aides-Project/comp-" + id),
              item["ownerID"] == .int(ownerID), item["filename"] == .string(id + "-" + version + ".zip"),
              item["digest"]?.text.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              item["commit"]?.text.wholeMatch(of: /[a-f0-9]{40}([a-f0-9]{24})?/) != nil,
              let size = item["size"]?.intValue, (1...5_242_880).contains(size),
              let entries = item["entries"]?.arrayValue, !entries.isEmpty,
              let capabilities = item["capabilities"]?.arrayValue else { throw invalid }
        var names = Set<String>()
        for entry in entries {
            let kind = try entry.field("kind")
            let name = try entry.field("id")
            guard entry.objectValue?.count == 2, EntryKind(rawValue: kind) != nil, PackageContract.validID(name),
                  names.insert(kind + ":" + name).inserted else { throw invalid }
        }
        var operations = Set<String>()
        for op in capabilities {
            try op.fields("connector operation effects availability adapter resources connection destination program", id)
            let connector = try op.field("connector")
            let operation = try op.field("operation")
            guard names.contains("connector:" + connector), PackageContract.validID(operation),
                  operations.insert(connector + ":" + operation).inserted,
                  ["http","files","storage","javascript","cli","mcp","browser","host"].contains(try op.field("adapter"))
            else { throw invalid }
            if op["adapter"] == .string("host") {
                guard channel == .v2,
                      try !PackageContract.precedes(item.field("minAidesVersion"), HostCapability.minimum)
                else { throw invalid }
            }
            _ = try op.packageArray("effects", id, choices: ["read","create","update","delete","execute","outbound"])
            _ = try op.packageArray("availability", id, choices: ["agent","view","widget","automation","script"])
            _ = try op.packageArray("resources", id)
            for key in ["effects","availability","resources"] {
                let values = op[key]?.strings ?? []
                guard values.allSatisfy(PackageContract.validID), Set(values).count == values.count, key == "resources" || !values.isEmpty else { throw invalid }
            }
            if op["connection"] != nil, !PackageContract.validID(try op.field("connection")) { throw invalid }
            if op["program"] != nil {
                let program = try op.field("program")
                guard ["/bin/pwd","/bin/ls"].contains(program) || program.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,127}/) != nil
                else { throw invalid }
            }
            if op["destination"] != nil { _ = try op.field("destination") }
            if let origin = op["destination"]?.stringValue {
                guard let domain = URL(string: origin)?.host, origin == "https://" + domain,
                      domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                          $0.wholeMatch(of: /[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?/) != nil
                      }) else { throw invalid }
            }
        }
    }
}

/// Reconstruct the review from the validated ZIP, including internal calls made by scripts.
enum CatalogDeclarations {
    static func verify(_ item: CJ, package: LocalImport, advertised: CJ?) throws -> Bool {
        let (manifest, definitions) = try PackageContract(files: package.files).validate()
        guard let bytes = package.files["component.json"] else { throw OfficialCatalog.invalid }
        let fields = try PackageJSON.decode(bytes, path: "component.json")
        for key in ["id","name","version","minAidesVersion","license"] {
            guard item[key] == fields[key] else { throw OfficialCatalog.changed }
        }
        let entries = manifest.entries.map { kind, entry in
            CJ.object(["kind": .string(kind.rawValue), "id": .string(entry.id)])
        }
        var capabilities = [CJ]()
        for connector in manifest.connectors ?? [] {
            guard let body = definitions[connector.entry] else { throw OfficialCatalog.invalid }
            var types = [CJ]()
            for resource in body["resources"]?.list ?? [] {
                if let type = resource["type"], !types.contains(type) { types.append(type) }
            }
            for op in body["operations"]?.list ?? [] {
                guard let execution = op["execution"] else { throw OfficialCatalog.invalid }
                var row: [String: CJ] = ["connector": .string(connector.id), "resources": .array(types)]
                row["operation"] = op["id"]
                row["adapter"] = execution["adapter"]
                row["program"] = execution["program"]
                for field in ["connection","availability","effects"] { row[field] = op[field] }
                if let url = execution["url"]?.stringValue, let domain = URL(string: url)?.host {
                    row["destination"] = .string("https://" + domain)
                } else if let connection = op["connection"] {
                    row["destination"] = body["connections"]?.list.first { $0["id"] == connection }?["origin"]
                }
                capabilities.append(.object(row))
            }
        }
        guard item["description"] == (fields["description"] ?? .string("")),
              item["entries"] == .array(entries), item["capabilities"] == .array(capabilities)
        else { throw OfficialCatalog.changed }
        // The index projects adapters, not individual host operations. Only
        // the verified archive can supply the exact required wire versions.
        let requirements = InstalledComponent.hostRequirements(manifest, definitions: definitions)
        guard HostCapability.accepts(requirements, advertised: HostCapability.advertisement),
              HostCapability.accepts(requirements, advertised: advertised) else {
            throw StorageError("This page requires a newer Aides client.")
        }
        return OAuthDelivery.referenced(by: manifest, definitions: definitions)
    }
}
