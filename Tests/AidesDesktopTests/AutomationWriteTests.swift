import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AutomationWriteTests {
    typealias D = AutomationDescriptor

    @Test func localFormulaSubsetExcludesExternalInputs() throws {
        for expression in ["=SUM(A1:B3)", "=ROUND($A$1 * 0.5,2)", "=IF(A1>0,A1,0)"] {
            #expect(try AutomationSession.formula(expression).stringValue == expression)
        }
        for invalid in ["=STOCK(A1)", "=HYPERLINK(\"x\")", "=Sheet1::B1", "=A1+\nB2", "=A1)", "text",
                        "=IMPORTXML(A1)", "=INDIRECT(A1)", "=" + String(repeating: "(", count: 17)] {
            #expect(throws: AppleFailure.invalid) { try AutomationSession.formula(invalid) }
        }
    }

    @Test func destinationAppearingWhileLeaseRefreshesIsNotOverwritten() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("Synthetic.pages")
        var count = 0
        let session = try AutomationSession(target: .pages, operation: "create", files: [.output(output)],
                                            notes: nil, terms: [], preflight: { _ in
            if count == 1 { try Data("other".utf8).write(to: output) }
        }) { _, _ in
            count += 1
            return try D.aeReference(.application.child(.document, .id("d")))
        }
        #expect(throws: AppleFailure.unknown) {
            try session.run { ae in
                let document = try ae.make(.document)
                try ae.save(document, to: output)
            }
        }
        #expect(count == 1)
        #expect(try Data(contentsOf: output) == Data("other".utf8))
    }

    @Test func confirmedNativeExportsUseOnlyTargetFormatAndNoSpeakerNotes() throws {
        for target in [AutomationTarget.pages, .numbers, .keynote] {
            try export(target)
        }
    }

    private func export(_ target: AutomationTarget) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("copy").appendingPathExtension(try #require(target.nativeExtension))
        try Data([0x50, 0x4b, 0x03, 0x04, 9]).write(to: copy)
        let output = folder.appendingPathComponent("result.pdf")
        let format = try AEExport.pdf.details(target)
        var opened = false
        let session = try AutomationSession(target: target, operation: "export", files: [.document(copy), .output(output)],
                                            notes: nil, terms: [format.code, "PxRC", "PxRA", "NxRC", "KxRC", "Kxps", "Kxpw"],
                                            preflight: { _ in }) { command, parameters in
            switch command {
            case .count: return D(int32: opened ? 1 : 0)
            case .open:
                opened = true
                return try D.aeReference(.application.child(.document, .id("d")))
            case .get:
                switch parameters["----"]?.forKeyword(automationCode("seld"))?.typeCodeValue {
                case automationCode("ID  "): return D(string: "d")
                case automationCode("file"): return D(fileURL: copy)
                default: return D(boolean: false)
                }
            case .pagesExport, .numbersExport, .keynoteExport:
                let allowed: [AutomationTarget: AutomationCommand] = [
                    .pages: .pagesExport, .numbers: .numbersExport, .keynote: .keynoteExport
                ]
                #expect(allowed[target] == command)
                #expect(parameters["exft"]?.enumCodeValue == automationCode(format.code))
                #expect(parameters[target == .keynote ? "kfil" : "pfil"]?.fileURLValue?.path == output.path)
                if target == .keynote {
                    let options = try #require(parameters["expr"])
                    #expect(options.forKeyword(automationCode("Kxpw"))?.enumCodeValue == automationCode("Kpwi"))
                    #expect(options.forKeyword(automationCode("Kxps"))?.booleanValue == false)
                    #expect(options.forKeyword(automationCode("KxRC"))?.booleanValue == false)
                }
                try Data("synthetic export".utf8).write(to: output)
                return .null()
            default: Issue.record("Unexpected action"); return .null()
            }
        }
        try session.run { ae in
            let document = try ae.open(copy)
            try ae.export(document, to: output, as: .pdf)
            let readBack = try ae.get(.id, of: document).text()
            let content = try Data(contentsOf: output)
            try ae.confirm(readBack == "d" && content == Data("synthetic export".utf8))
        }
    }

    @Test func keynoteGlobalControlsRefuseAmbiguousTarget() throws {
        let doc = AEObject.application.child(.document, .id("ours"))
        let session = try AutomationSession(target: .keynote, operation: "next", files: [], notes: nil, terms: [],
                                            presenting: doc, preflight: { _ in }) { command, parameters in
            switch command {
            case .get:
                if parameters["----"]?.forKeyword(automationCode("seld"))?.typeCodeValue == automationCode("Plng") {
                    return D(boolean: true)
                }
                return D(string: "ours")
            case .count: return D(int32: 2)
            default: Issue.record("Must not control another show"); return .null()
            }
        }
        #expect(throws: AppleFailure.conflict) { try session.control(.next, document: doc) }
    }
}
