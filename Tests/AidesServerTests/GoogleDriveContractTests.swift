#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GoogleDriveContractTests {
    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf:URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/GoogleDrive/" + name + ".json"))
    }

    static func archive() throws -> LocalImport {
        var files = [String:Data]()
        let manifest = try String(decoding:fixture("component"),as:UTF8.self)
            .replacingOccurrences(of:"\"demo\"",with:"\"google-drive\"")
        files["component.json"] = Data(manifest.utf8)
        for purpose in GoogleDrivePurpose.allCases {
            files["connector/" + purpose.rawValue + ".json"] = try fixture(purpose.rawValue)
        }
        return LocalImport(source:try TaskBasis.fingerprint(files),files:files)
    }

    static func install(_ f: AccountFixture, trusted: Bool = true, override: LocalImport? = nil) async throws -> UUID {
        let archive = try override ?? archive()
        let registry = ComponentRegistry(workspace:f.service.host.directory)
        return try await f.service.store.update { state in
            try registry.install(archive,state:&state)
            var package = try #require(state.installed?.values.first { $0.manifest.id == "google-drive" })
            if trusted {
                // Synthetic catalog metadata after the isolated fixture import.
                package.github = ComponentOrigin(repository:"Aides-Project/comp-google-drive",ownerID:368857922,
                    repositoryID:1508706315,version:"1.0.0",digest:package.source)
                package.digest = package.source
                state.installed?[package.storageKey] = package
            }
            return try #require(package.installation)
        }
    }

    @Test func sdkFixtures() throws {
        let archive = try Self.archive()
        _ = try PackageContract(files:archive.files).validate()
        let cases = try PackageJSON.decode(Self.fixture("invalid"),path:"invalid").list
        #expect(cases.count >= 24)
        for row in cases {
            let entry = try row.field("entry")
            let body = try PackageJSON.decode(Self.fixture(entry),path:entry)
            let path = try #require(row["path"]?.list)
            let mutation = try Self.replace(body,path:path[...],value:#require(row["value"]))
            #expect(throws:StorageError.self) {
                try GoogleDriveContract.validate(mutation,entry:entry,minimum:"0.8.1")
            }
        }
        for purpose in GoogleDrivePurpose.allCases {
            let body = try PackageJSON.decode(Self.fixture(purpose.rawValue),path:"drive")
            #expect(throws:StorageError.self) {
                try GoogleDriveContract.validate(body,entry:purpose.rawValue,minimum:"0.8.0")
            }
            #expect(throws:StorageError.self) {
                try GoogleDriveContract.validate(body,entry:"alias",minimum:"0.8.1")
            }
        }
        for host in ["www.googleapis.com","drive.googleapis.com","drivemcp.googleapis.com"] {
            let op = CJ.object(["id":.string("example"),"execution":.object(["url":.string("https://" + host.uppercased() + ".:443/api")])])
            #expect(throws:StorageError.self) {
                try GoogleDriveContract.validate(.object(["operations":.array([op])]),entry:"alias",minimum:"0.8.1")
            }
        }
    }

    private static func replace(_ node: CJ?, path: ArraySlice<CJ>, value: CJ) throws -> CJ {
        guard let key = path.first else { return value }
        if let index = key.intValue {
            var items = try #require(node?.list)
            items[index] = try replace(items[index],path:path.dropFirst(),value:value)
            return .array(items)
        }
        let name = try #require(key.stringValue)
        var fields = try #require(node?.objectValue)
        fields[name] = try replace(fields[name],path:path.dropFirst(),value:value)
        return .object(fields)
    }
}
#endif
