import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// The same vectors run in the components CLI (conformance/oauth).
struct OAuthServiceProfileTests {
    private func fixture(_ name: String) throws -> Data {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/OAuthService")
        return try Data(contentsOf: directory.appending(path: name + ".json"))
    }

    private func object(_ name: String) throws -> CJ {
        try JSONDecoder().decode(CJ.self, from: fixture(name))
    }

    private func installed(_ connector: CJ, _ source: CJ, prefix: String = "") throws -> InstalledComponent {
        let files = try ["component.json": fixture(prefix + "component"), "connector/demo.json": JSONEncoder().encode(connector)]
        let (manifest, definitions) = try PackageContract(files: files).validate()
        let digest = try TaskBasis.fingerprint(files)
        let origin = try ComponentOrigin(repository: source.field("repository"), ownerID: #require(source["ownerID"]?.intValue),
            repositoryID: #require(source["repositoryID"]?.intValue), version: manifest.version, digest: digest)
        return InstalledComponent(manifest: manifest, source: digest, hashes: files.mapValues(LocalImport.digest),
                                  installation: UUID(), github: origin, digest: digest, definitions: definitions)
    }

    private func replacing(_ object: CJ, at path: ArraySlice<CJ>, with value: CJ) throws -> CJ {
        guard let key = path.first else { return value }
        if let index = key.intValue {
            var array = try #require(object.arrayValue)
            array[index] = try replacing(array[index], at: path.dropFirst(), with: value)
            return .array(array)
        }
        var fields = try #require(object.objectValue)
        fields[key.text] = try replacing(fields[key.text] ?? .null, at: path.dropFirst(), with: value)
        return .object(fields)
    }

    @Test func snapshotAndInstallation() throws {
        let snapshot = try OAuthServiceSnapshot(payload: fixture("payload"))
        #expect(snapshot.profiles.count == 1)
        let profile = try #require(snapshot.profiles.first)
        #expect(profile.isActive)
        #expect(profile.nameZh == "示例")
        #expect(profile.scopes == ["read": "items.read"])
        #expect(profile.read.fields == ["title"])
        #expect(profile.profileID == "oauth.demo")
        let connector = try object("connector")
        let op = try #require(connector["operations"]?.list.first)
        #expect(profile.matches(operation: op))
        let package = try installed(connector, object("source"))
        #expect(profile.matches(package))
        var local = package
        local.github = nil
        #expect(!profile.matches(local))
        var unverified = package
        unverified.digest = nil
        #expect(!profile.matches(unverified))
        var detached = package
        detached.installation = nil
        #expect(!profile.matches(detached))
        try snapshot.checkTime(snapshot.issuedAt.addingTimeInterval(-300))
        try snapshot.checkTime(snapshot.expiresAt.addingTimeInterval(-1))
        #expect(throws: StorageError.self) { try snapshot.checkTime(snapshot.issuedAt.addingTimeInterval(-301)) }
        #expect(throws: StorageError.self) { try snapshot.checkTime(snapshot.expiresAt) }
    }

    @Test(arguments:["","v2/"])
    func sharedInvalidVectors(_ prefix: String) throws {
        let payload = try object(prefix + "payload")
        let connector = try object(prefix + "connector")
        let source = try object("source")
        let snapshot = try OAuthServiceSnapshot(payload: fixture(prefix + "payload"))
        let profile = try #require(snapshot.profiles.first)
        let valid = try installed(connector,source,prefix:prefix)
        #expect(profile.matches(valid))
        let examples = try object(prefix + "invalid").list
        #expect(examples.count >= 50)
        for (index, row) in examples.enumerated() {
            let target = try row.field("target")
            let path = try #require(row["path"]?.arrayValue)
            let original = target == "payload" ? payload : target == "source" ? source : connector
            let changed = try replacing(original, at: path[...], with: #require(row["value"]))
            switch target {
            case "payload":
                let bytes = try JSONEncoder().encode(changed)
                #expect(throws: StorageError.self, "payload case \(index)") { try OAuthServiceSnapshot(payload: bytes) }
            case "connector":
                #expect(throws: StorageError.self, "connector case \(index)") { try installed(changed, source,prefix:prefix) }
            case "source":
                let package = try installed(connector, changed,prefix:prefix)
                #expect(!profile.matches(package), "source case \(index)")
            case "match":
                let package = try installed(changed, source,prefix:prefix)
                #expect(!profile.matches(package), "reference case \(index)")
            default: Issue.record("Unknown fixture target")
            }
        }
    }

    @Test func rejectAmbiguousWireData() throws {
        let original = try fixture("payload")
        let text = String(decoding: original, as: UTF8.self)
        for replacement in [#""revision":1,"revision":1"#, #""revi\u0073ion":1,"revision":1"#,
                            #""revision":1e0"#, #""revision":1.0"#, #""revision":9007199254740992"#] {
            let bytes = Data(text.replacingOccurrences(of: #""revision": 1"#, with: replacement).utf8)
            #expect(throws: StorageError.self) { try OAuthServiceSnapshot(payload: bytes) }
        }
        for bytes in [Data([0xef, 0xbb, 0xbf]) + original, original + Data([0xff]),
                      original + Data(repeating: 32, count: OAuthServiceSnapshot.maximumBytes)] {
            #expect(throws: StorageError.self) { try OAuthServiceSnapshot(payload: bytes) }
        }
    }

    @Test func statusAndGrantIdentity() throws {
        let fields = try #require(object("payload")["profiles"]?.list.first?.objectValue)
        let profile = try OAuthServiceProfile(.object(fields))
        var renamed = fields
        renamed["name"] = .string("New label")
        renamed["nameZh"] = nil
        renamed["revision"] = .int(2)
        let updated = try OAuthServiceProfile(.object(renamed))
        #expect(updated != profile)
        #expect(updated.semanticDigest == profile.semanticDigest)
        for (key, value) in [("status", CJ.string("disabled")), ("status", .string("withdrawn")),
                             ("minimumCapability", .int(2)), ("repositoryID", .int(123)),
                             ("clientID", .string("new")), ("identityField", .string("user")),
                             ("tokenURL", .string("https://auth.example.com/v2/token")),
                             ("scopes", .object(["read": .string("restricted")]))] {
            var changed = fields
            changed[key] = value
            let next = try OAuthServiceProfile(.object(changed))
            #expect(profile.semanticDigest != next.semanticDigest)
            #expect(next.isActive == (key != "status" && key != "minimumCapability"))
        }
    }

    @Test func conflictingSourcesAndReservedServices() throws {
        var snapshot = try #require(object("payload").objectValue)
        let profile = try #require(snapshot["profiles"]?.list.first)
        var fields = try #require(profile.objectValue)
        func rename(_ id: String) {
            for key in ["id", "entry", "declaration"] { fields[key] = .string(id) }
            fields["callbackPath"] = .string("/oauth/" + id)
        }
        for id in ComponentOAuthService.allCases.map(\.rawValue) + ["cloudflare", "icloudsmtp", "chatgpt"] {
            rename(id)
            #expect(throws: StorageError.self) { try OAuthServiceProfile(.object(fields)) }
        }
        rename("second")
        func bytes(_ profiles: [CJ]) throws -> Data {
            snapshot["profiles"] = .array(profiles)
            return try JSONEncoder().encode(snapshot)
        }
        _ = try OAuthServiceSnapshot(payload: bytes([profile, .object(fields)]))
        _ = try OAuthServiceSnapshot(payload: bytes([]))
        #expect(throws: StorageError.self) { try OAuthServiceSnapshot(payload: bytes([profile, profile])) }
        #expect(throws: StorageError.self) { try OAuthServiceSnapshot(payload: bytes([.object(fields), profile])) }
        fields["repositoryID"] = .int(2)
        #expect(throws: StorageError.self) { try OAuthServiceSnapshot(payload: bytes([profile, .object(fields)])) }
        fields["repositoryID"] = profile["repositoryID"]
        fields["component"] = .string("fork")
        fields["repository"] = .string("Aides-Project/comp-fork")
        #expect(throws: StorageError.self) { try OAuthServiceSnapshot(payload: bytes([profile, .object(fields)])) }
    }
}
