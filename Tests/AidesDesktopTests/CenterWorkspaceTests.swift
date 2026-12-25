import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct CenterWorkspaceTests {
    @Test func currentRequiresCompleteVersionBoundResultsAndSuccessfulCheck() {
        let digest = ComponentJSON.string(String(repeating: "d", count: 64))
        let package = ComponentJSON.object(["id": .string(UUID().uuidString), "digest": digest,
                                            "manifest": .object(["version": .string("1.0.0")])])
        let row = ComponentJSON.object(["installation": .string(package.fieldID), "digest": digest,
                                        "status": .string("current"), "version": .string("1.0.0")])
        func summary(_ rows: [ComponentJSON], supported: Bool = true, checked: Bool = true,
                     count: Int = 0, failure: String? = nil, checking: Bool = false) -> CenterCheckSummary {
            CenterCheckSummary(installations: [package], rows: rows, pending: count, supported: supported,
                               checkedAt: checked ? Date() : nil, failure: failure, checking: checking)
        }
        #expect(summary([row]).allCurrent)
        var stale = summary([row])
        stale.verified = false
        #expect(!stale.allCurrent)
        #expect(summary([row.updating("status", .string("installed"))]).allCurrent)
        #expect(!summary([]).allCurrent)
        #expect(!summary([row, row]).allCurrent)
        #expect(!summary([row], supported:false).allCurrent)
        #expect(!summary([row], checked:false).allCurrent)
        #expect(!summary([row], count:1).allCurrent)
        #expect(!summary([row], checking:true).allCurrent)
        #expect(!summary([row], failure:"offline").allCurrent)
        #expect(summary([row], failure:"offline").retry)
        #expect(!summary([row.updating("installation", .string(UUID().uuidString))]).allCurrent)
        #expect(!summary([row.updating("version", .string("1.1.0"))]).allCurrent)
        #expect(!summary([row.updating("digest", .string("changed"))]).allCurrent)
        for status in ["review", "incompatible", "withdrawn", "blocked", "unavailable", "unknown"] {
            let result = summary([row.updating("status", .string(status))])
            #expect(!result.allCurrent)
            #expect(result.retry == (status == "unavailable"))
        }
    }

    @Test func capabilityChangesAreScopedToOperationsAndNeverDisplayURLPaths() throws {
        let operation = ComponentJSON.object([
            "id": .string("list"), "effects": .array([.string("read")]), "availability": .array([.string("view")]),
            "execution": .object(["adapter": .string("http"), "url": .string("https://old.example.test/private")])
        ])
        let package = ComponentJSON.object([
            "connectors": .object(["files": .object([
                "resources": .array([.object(["type": .string("folder")])]), "operations": .array([operation])
            ])])
        ])
        let cap = ComponentJSON.object([
            "connector": .string("files"), "operation": .string("list"), "resources": .array([.string("folder")]),
            "effects": .array([.string("read")]), "availability": .array([.string("view")]),
            "adapter": .string("http"), "destination": .string("https://old.example.test")
        ])
        func changes(_ target: [ComponentJSON]) -> [String]? {
            CenterUpdateImpact.changes(package: package, entry: .object(["capabilities": .array(target)]))
        }
        #expect(changes([cap]) == [])
        #expect(changes([])?.count == 1)
        #expect(changes([cap.updating("effects", .array([.string("delete")]))])?.count == 1)
        #expect(changes([cap.updating("resources", .array([]))])?.count == 1)
        #expect(changes([cap.updating("operation", .string("write"))])?.count == 2)
        let line = try #require(changes([cap.updating("destination", .string("https://new.example.test"))])?.first)
        #expect(line.contains("old.example.test") && line.contains("new.example.test") && !line.contains("private"))
        #expect(CenterUpdateImpact.changes(package: nil, entry: cap) == nil)
        #expect(CenterUpdateImpact.changes(package: package, entry: nil) == nil)
    }
}
