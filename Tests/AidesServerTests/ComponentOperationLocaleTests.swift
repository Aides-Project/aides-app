import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ComponentOperationLocaleTests {
    @Test func catalogIncludesOnlyStaticOperationTitlesBeforeActivation() throws {
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data("""
        {"schemaVersion":1,"id":"sample","name":"Sample","version":"1.0.0",
         "connectors":[{"id":"main","entry":"a","name":"Primary"}]}
        """.utf8))
        let operations: [CJ] = [
            .object(["id": .string("first"), "name": .string("@l10n:feature.first"),
                     "description": .string("@l10n:unrelated")]),
            .object(["id": .string("second"), "name": .string("Save event")]),
            .object(["id": .string("third"), "name": .string("Never this label")])
        ]
        let en: CJ = .object(["feature.first": .string("Find"), "op.second": .string("Save event"),
                              "op.third": .string("Different action"), "unrelated": .string("Page only")])
        let zh: CJ = .object(["feature.first": .string("查找"), "op.second": .string("保存日程"),
                              "op.third": .string("无关动作"), "unrelated": .string("页面专用")])
        let package = InstalledComponent(manifest: manifest, source: "local", hashes: [:], installation: UUID(),
                                         definitions: ["a": .object(["operations": .array(operations)]),
                                                       "locales/en.json": en, "locales/zh-Hans.json": zh])
        var state = ServerState()
        state.installed = [package.storageKey: package]
        func catalog(_ fields: [String: CJ]) throws -> CJ {
            let result = try state.componentCatalog(.object(fields))
            return try #require(result["installations"]?.list.first)
        }
        var fields = ["localeCapability": CJ.int(NativePresentation.localizedVersion)]
        let item = try catalog(fields)
        for (tag, table) in ["en": en, "zh-Hans": zh] {
            let labels = try #require(item["locales"]?[tag])
            #expect(labels["feature.first"] == table["feature.first"])
            #expect(labels["op.second"] == table["op.second"])
            #expect(labels["op.third"] == nil)
            #expect(labels["unrelated"] == nil)
        }
        #expect(try catalog([:])["locales"] == nil)
        fields["knownLocales"] = .object([package.storageKey: try #require(item["localeStamp"])])
        #expect(try catalog(fields)["locales"] == nil)
    }
}
