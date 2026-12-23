import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct NumbersTransactionTests {
    private typealias D = AutomationDescriptor

    /// Synthetic document with two sheets and two tables per sheet. The
    /// selected second sheet also contains a table named Budget.
    private final class Workbook {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        let bytes = Data([0x50, 0x4b, 3, 4, 5])
        var source: URL { root.appending(path: "Budget.numbers") }
        var staged: URL?
        var candidate: Data?
        var output: URL { staged ?? root.appending(path: "Result.numbers") }
        var document: URL?
        var id = "initial"
        var saved = false
        var changes = 0
        var formula = ""
        var fault = ""
        var addresses = Set<String>()
        let generation = UUID()

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try bytes.write(to: source)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func session(_ operation: String) throws -> AutomationSession {
            try AutomationSession(target: .numbers, operation: operation,
                files: [.document(source), .output(output), .verification(output, AutomationVerification { [bytes] data in
                    guard bytes == data else { throw AppleFailure.invalid }
                })], notes: nil, terms: ["NmSh", "NmTb", "NmCl", "tmpl"], preflight: { _ in }, transport: send)
        }

        func run(_ operation: String, _ args: [String: ComponentJSON]) throws -> NumbersTransaction {
            let plan = try NumbersPlan(operation: operation, input: .object(args))
            return try session(operation).run {
                try NumbersTransaction.run(plan, ae: $0, source: source, output: output, version: "v1", generation: generation)
            }
        }

        func send(_ command: AutomationCommand, _ args: [String: D]) throws -> D {
            let ref = args["----"]
            let field = ref?.forKeyword(automationCode("seld"))?.typeCodeValue
            let object = ref?.forKeyword(automationCode("from"))
            let kind = object?.forKeyword(automationCode("want"))?.typeCodeValue
            let selector = object?.forKeyword(automationCode("seld"))
            var address = ""
            if kind == automationCode("NmCl") {
                let table = object?.forKeyword(automationCode("from"))
                let sheet = table?.forKeyword(automationCode("from"))
                #expect(table?.forKeyword(automationCode("seld"))?.int32Value == 2)
                #expect(sheet?.forKeyword(automationCode("seld"))?.int32Value == 2)
                address = try #require(selector?.stringValue)
                addresses.insert(address)
            }
            switch command {
            case .count:
                switch args["kocl"]?.typeCodeValue {
                case automationCode("docu"): return D(int32: document == nil ? 0 : 1)
                case automationCode("tmpl"): return D(int32: 21)
                default: return D(int32: 2)
                }
            case .open:
                document = try #require(ref?.atIndex(1)?.fileURLValue)
                if document == output { id = "reopened" }
                return try D.aeReference(.application.child(.document, .id(id)))
            case .close: document = nil; return .null()
            case .exists: return D(boolean: document != nil)
            case .save:
                try (candidate ?? bytes).write(to: output, options: .withoutOverwriting)
                saved = true
                document = output
                return .null()
            case .set:
                #expect(address == "B4")
                #expect(field == automationCode("NMCv"))
                changes += 1
                formula = try #require(args["data"]?.stringValue)
                return .null()
            case .get:
                switch field {
                case automationCode("ID  "):
                    return D(string: kind == automationCode("tmpl") ? "private-template" : id)
                case automationCode("file"): return D(fileURL: try #require(document))
                case automationCode("imod"), automationCode("pwpt"), automationCode("NMTf"): return D(boolean: false)
                case automationCode("pnam"):
                    if kind == automationCode("NmCl") { return D(string: address) }
                    if kind == automationCode("tmpl") { return D(string: "Template") }
                    if kind == automationCode("NmSh") { return D(string: selector?.int32Value == 1 ? "Old" : "新预算") }
                    return D(string: selector?.int32Value == 1 ? "Income" : "Budget")
                case automationCode("NmTr"): return D(int32: 5)
                case automationCode("NmTc"): return D(int32: 2)
                case automationCode("NmHr"), automationCode("NmHC"): return D(int32: 1)
                case automationCode("NmFr"): return D(int32: 0)
                case automationCode("NMCf"):
                    if fault == "dependency" && address == "B2" { return D(string: "=A1") }
                    if address != "B4" || formula.isEmpty { return .null() }
                    return D(string: fault == "formula" && saved ? "=4" : formula)
                case automationCode("NMCv"):
                    if address != "B4" { return D(double: 2) }
                    return D(double: fault == "value" && saved ? 3.999 : 4)
                case automationCode("NMfv"):
                    if address != "B4" { return D(string: "2.00") }
                    return D(string: fault == "display" && saved ? "4" : "4.00")
                default: throw AppleFailure.invalid
                }
            default: Issue.record("Unexpected dispatch"); return .null()
            }
        }
    }

    private let selected: [String: ComponentJSON] = ["sheet": .string("新预算"), "table": .string("Budget"),
                                                    "range": .string("B2:B4")]

    private var formula: [String: ComponentJSON] {
        selected.merging(["address": .string("B4"), "expression": .string("=SUM(B2:B3)"),
                          "version": .string("v1"), "name": .string("Budget2.numbers")]) { $1 }
    }

    @Test func inspectAndCSVReadOnlyTheApprovedSheetTableAndRectangle() throws {
        let app = try Workbook()
        let summary = try app.run("inspect", [:])
        #expect(summary.result["version"] == .string("v1"))
        #expect(summary.result["catalog"]?.arrayValue?.count == 4)
        #expect(app.addresses.isEmpty)
        let read = try app.run("inspect", selected)
        #expect(app.addresses == ["B2", "B3", "B4"])
        #expect(read.result["cells"]?.arrayValue?.count == 3)
        let csv = try app.run("export", selected.merging(["format": .string("csv"), "version": .string("v1"),
                                                         "name": .string("Selected.csv")]) { $1 })
        #expect(csv.csv == Data("\"2.00\"\r\n\"2.00\"\r\n\"4.00\"\r\n".utf8))
        #expect(app.document == nil && !app.saved)
        #expect(try Data(contentsOf: app.source) == app.bytes)
    }

    @Test func formulaResultMustSurviveActualReopenInAllThreeRepresentations() throws {
        let app = try Workbook()
        let result = try app.run("formula", formula)
        let cells = try #require(result.result["cells"]?.arrayValue)
        #expect(cells.count == 1)
        #expect(cells[0]["formula"] == .string("=SUM(B2:B3)"))
        #expect(cells[0]["display"] == .string("4.00"))
        #expect(cells[0]["value"] == .string("4.0"))
        #expect(app.changes == 1 && app.document == nil && app.saved && app.id == "reopened")
        #expect(try Data(contentsOf: app.source) == app.bytes)
        for fault in ["formula", "value", "display", "dependency"] {
            let other = try Workbook()
            other.fault = fault
            #expect(throws: AppleFailure.unknown) { try other.run("formula", formula) }
            #expect(other.changes == (fault == "dependency" ? 0 : 1))
        }
    }

    @MainActor
    @Test func stagedFormulaPublishesOnlyTheBoundReopenedCopy() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let original = try IWorkSample.archive([("Index/Tables/Tile.iwa", Data([1]))])
        let candidate = try IWorkSample.archive([("Index/Tables/Tile.iwa", Data([2]))])
        let source = sample.root.appending(path: "Budget.numbers")
        try original.write(to: source)
        let access = try IWorkAccess(vault: sample.vault(), protected: { [] })
        let choice = IWorkChoice(document: source, image: nil, folder: sample.root)
        let record = try await IWorkBookmark.create(choice,
            request: sample.sourceRequest(.numbers, actions: ["inspect", "formula"]), target: .numbers, access: access)
        let args = formula.merging(["version": .string(record.version)]) { $1 }
        let call = sample.work("formula", record.grant.resource.uuidString, profile: "apple.numbers", input: .object(args))
        let request = AppleServiceRequest(invocation: call, expires: .now.addingTimeInterval(30), validate: {})
        let plan = try NumbersPlan(operation: "formula", input: call.input)
        try await IWorkFiles.run(request, target: .numbers, access: access, source: true,
                                 version: plan.version, name: plan.name) { stage in
            let app = try Workbook()
            app.staged = stage.output
            app.candidate = candidate
            let session = try AutomationSession(target: .numbers, operation: plan.operation, files: stage.files,
                notes: nil, terms: ["NmSh", "NmTb", "NmCl"], preflight: { _ in }, transport: app.send)
            let result = try session.run {
                try NumbersTransaction.run(plan, ae: $0, source: stage.document, output: stage.output,
                                           version: stage.version, generation: call.generation)
            }
            #expect(app.id == "reopened" && app.document == nil)
            #expect(result.result["cells"]?.arrayValue?.first?["formula"] == .string("=SUM(B2:B3)"))
            #expect(try await stage.readOutput() == candidate)
            _ = try await stage.publish()
        }
        #expect(try Data(contentsOf: source) == original)
        #expect(try Data(contentsOf: sample.root.appending(path: "Budget2.numbers")) == candidate)
        await #expect(throws: AppleFailure.conflict) {
            try await IWorkFiles.run(request, target: .numbers, access: access, source: true,
                                     version: plan.version, name: plan.name) { _ in Issue.record("Repeated publication") }
        }
    }

    @Test func staleVersionAndStaleTemplateCannotBeUsed() throws {
        let app = try Workbook()
        #expect(throws: AppleFailure.conflict) { try app.run("formula", formula.merging(["version": .string("old")]) { $1 }) }
        #expect(app.document == nil && app.changes == 0)
        let page = try app.session("templates").run {
            try NumbersTransaction.templates($0, offset: 0, generation: app.generation)
        }
        #expect(page["items"]?.arrayValue?.count == 20)
        #expect(page["next"]?.intValue == 20)
        let key = try #require(page["items"]?.arrayValue?.first?["id"]?.stringValue)
        #expect(!key.contains("private-template"))
        let other = try Workbook()
        #expect(throws: AppleFailure.conflict) {
            try other.run("create", ["template": .string(key), "name": .string("copy.numbers")])
        }
        _ = try NumbersPlan(operation: "create", input: .object(["name": .string("copy.numbers"), "template": .string("")]))
    }
}
