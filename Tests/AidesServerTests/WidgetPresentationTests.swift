import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WidgetPresentationTests {
    /// Byte-identical to components/conformance/widget-presentation.json.
    private func corpus() throws -> CJ {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ComponentContract/widget-presentation.json")
        return try PackageJSON.decode(Data(contentsOf: file), path: file.lastPathComponent)
    }

    private func files(_ page: CJ, locales: CJ, kind: String = "widget", minimum: String = "0.8.6") throws -> [String:Data] {
        let path = kind + "s/agenda.json"
        let entry = CJ.object(["id": .string("agenda"), "entry": .string(path), "name": .string("Agenda")])
        let root = CJ.object(["schemaVersion": .int(1), "minAidesVersion": .string(minimum),
                              "id": .string("sample"), "name": .string("Sample"), "version": .string("1.0.0"),
                              kind + "s": .array([entry])])
        let encoder = JSONEncoder()
        var result = try ["component.json": encoder.encode(root), path: encoder.encode(page)]
        for (tag, table) in locales.objectValue ?? [:] {
            result["locales/" + tag + ".json"] = try encoder.encode(table)
        }
        return result
    }

    @Test func installationAndLocalPreviewMatchCLI() throws {
        let fixture = try corpus()
        let cases = try #require(fixture["cases"]?.arrayValue)
        #expect(cases.count >= 80)
        for item in cases {
            let minimum = try item.field("minAidesVersion")
            let archive = try files(#require(item["page"]), locales: #require(item["locales"] ?? fixture["locales"]),
                                    kind: item.field("kind"), minimum: minimum)
            let valid = item["valid"] == .bool(true) && (try? PackageContract.supports(minimum)) == true
            let installation = try? PackageContract(files: archive).validate()
            let preview = try? ComponentMessages.preflight(archive)
            let name = try item.field("name")
            #expect((installation != nil) == valid, "install: \(name)")
            #expect((preview != nil) == valid, "preview: \(name)")
        }
    }

    @Test func duplicateAliasesRejectedBeforeDecoding() throws {
        let fixture = try corpus()
        var archive = try files(#require(fixture["page"]), locales: #require(fixture["locales"]))
        let path = "widgets/agenda.json"
        let page = String(decoding: try #require(archive[path]), as: UTF8.self)
        let duplicate = page.replacingOccurrences(of: #""maxRows":1"#, with: #""maxR\u006fws":1,"maxRows":1"#)
        #expect(duplicate != page)
        archive[path] = Data(duplicate.utf8)
        #expect(throws: StorageError.self) { try ComponentMessages.preflight(archive) }
        #expect(throws: StorageError.self) { try PackageContract(files: archive).validate() }
    }

    @Test func combiningCharactersCannotDisguiseExpressionPrefixes() throws {
        let page = try #require(corpus()["page"])
        let sample = try #require(try WidgetPresentation.parse(page))
        for prefix in ["@l10n:", "$state.", "$row.", "$data.", "$result."] {
            let fields: [String:CJ] = ["sample.event": .string(prefix + "\u{301}title"),
                                      "sample.time": .string("09:30"), "sample.room": .string("North")]
            #expect(throws: StorageError.self) { try sample.validate(locales: ["en": .object(fields)]) }
        }
    }

    @Test func useBoundedStaticRowsOnlyOnNegotiatedPeers() throws {
        let page = try #require(corpus()["page"])
        let sample = try #require(try WidgetPresentation.parse(page))
        #expect(sample.rows.count == 1)
        #expect(sample.rows.first?.value == "@l10n:sample.time")
        #expect(sample.size == .medium)
        #expect(WidgetGridSize.allCases.map { sample.maxRows(for: $0) } == [1,3,6])
        #expect(sample.messageKeys == ["sample.event", "sample.time", "sample.room"])
        #expect(NativePresentation.livePage(page)["widgetPresentation"] == nil)
        #expect(NativePresentation.livePage(page)["layout"] == page["layout"])
        let invalidLegacy = CJ.object(["size": .string("1x2")])
        #expect(NativePresentation.livePage(invalidLegacy)["size"] == nil)
        #expect(throws: StorageError.self) { try WidgetPresentation.parse(invalidLegacy) }
        let required = CJ.object(["widgetPresentation": .int(1)])
        #expect(HostCapability(rawValue: "widgetPresentation") == nil)
        #expect(!HostCapability.accepts(required, advertised: HostCapability.capabilities(for: "0.8.5")))
        #expect(HostCapability.accepts(required, advertised: HostCapability.capabilities(for: "0.8.6")))
        #expect(!WidgetPresentation.negotiated(with: nil))
        #expect(!WidgetPresentation.negotiated(with: .object(["widgetPresentation": .int(2)])))
    }
}
