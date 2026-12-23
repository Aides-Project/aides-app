import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Exercise typed requests and real descriptor coding without contacting Pages.
final class PagesFixture {
    typealias D = AutomationDescriptor
    var hasBody = true
    var saved = false
    var dirty = false
    var text = "Monthly report\n月报"
    var templateID = "t"
    var sizes = [String: Int]()
    var values = [String: D]()
    var overridden = [String: D]()
    var sets = [String]()
    var doc: AEObject { AEObject.application.child(.document, .id(docID)) }
    var docID = "staged"
    var openCount = 0
    var closed = [String]()
    var exported: UInt32?
    var suffix = "pages"
    let generation = UUID()
    let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    var stage: IWorkStage?
    var nativeBytes = Data([0x50, 0x4b, 3, 4, 2])
    var copy: URL { stage?.document ?? folder.appendingPathComponent("source.pages") }
    var output: URL { stage?.output ?? folder.appendingPathComponent("saved." + suffix) }
    var image: URL { folder.appendingPathComponent("illustration.png") }

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([0x50, 0x4b, 0x03, 0x04, 1]).write(to: copy)
        try Data([1]).write(to: image)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func session(_ operation: String) throws -> AutomationSession {
        let terms: Set<String> = ["cpar", "NmTb", "NMRw", "NmCl", "cpla", "cPag", "cSec", "shtx", "sshp",
                                  "imag", "tmpl", "ctxt", "Ppdf", "Pwrd", "Pepu", "PxRC", "PxRA"]
        return try AutomationSession(target: .pages, operation: operation,
                                     files: stage?.files ?? [.document(copy), .output(output), .image(image),
                                             .verification(output, AutomationVerification { data in
                                                 guard data == Data([0x50, 0x4b, 3, 4, 2]) else { throw AppleFailure.invalid }
                                             })], notes: nil,
                                     terms: terms, preflight: { _ in }) { [self] command, args in
            let ref = args["----"]
            let field = ref?.forKeyword(automationCode("seld"))?.typeCodeValue ?? 0
            let kind = ref?.forKeyword(automationCode("want"))?.typeCodeValue ?? 0
            func key(_ code: String) -> String {
                guard code == "NMCv" else { return code }
                let cell = ref?.forKeyword(automationCode("from"))
                let row = cell?.forKeyword(automationCode("from"))
                let r = row?.forKeyword(automationCode("seld"))?.int32Value ?? 0
                let c = cell?.forKeyword(automationCode("seld"))?.int32Value ?? 0
                return "\(code).\(r).\(c)"
            }
            switch command {
            case .get:
                let code = Self.code(kind == automationCode("prop") ? field : kind)
                if let value = overridden[code] ?? values[key(code)] { return value }
                switch code {
                case "ID  ":
                    let from = ref?.forKeyword(automationCode("from"))?.forKeyword(automationCode("want"))?.typeCodeValue
                    return D(string: from == automationCode("docu") ? docID : templateID)
                case "pnam": return D(string: "Essay")
                case "file": return D(fileURL: saved ? output : copy)
                case "imod": return D(boolean: dirty)
                case "pwpt": return D(boolean: false)
                case "pDbo": return D(boolean: hasBody)
                case "pTxt":
                    if !hasBody { Issue.record("Layout attempted a body read") }
                    return D(string: text)
                case "cpar", "pDTx", "cpla": return D(string: text)
                case "cplt": return D(string: "month")
                case "NMCf": return .null()
                default: throw AppleFailure.invalid
                }
            case .count:
                let code = Self.code(try #require(args["kocl"]?.typeCodeValue))
                if code == "docu" { return D(int32: Int32(openCount)) }
                if !hasBody, code == "cpar" { Issue.record("Layout attempted a paragraph count") }
                return D(int32: Int32(sizes[code] ?? 1))
            case .make:
                let code = Self.code(try #require(args["kocl"]?.typeCodeValue))
                if code == "docu" { openCount += 1; return try D.aeReference(doc) }
                let kind = try #require(AEKind(rawValue: code))
                sizes[code] = (sizes[code] ?? 1) + 1
                if let properties = args["prdt"] {
                    for name in ["sitw", "sith", "sipo", "NmTr", "NmTc", "dscr"] {
                        values[name] = properties.forKeyword(automationCode(name))
                    }
                }
                return try D.aeReference(doc.child(kind, .index(sizes[code] ?? 1)))
            case .open:
                openCount += 1
                if saved { docID = "reopened" }
                return try D.aeReference(doc)
            case .save:
                saved = true
                try nativeBytes.write(to: output, options: .withoutOverwriting)
                return .null()
            case .close:
                #expect(ref?.forKeyword(automationCode("seld"))?.stringValue == docID)
                closed.append(docID)
                openCount -= 1
                return .null()
            case .exists: return D(boolean: openCount > 0)
            case .pagesExport:
                exported = args["exft"]?.enumCodeValue
                #expect(args["pfil"]?.fileURLValue?.path == output.path)
                #expect(args["expr"]?.forKeyword(automationCode("PxRC"))?.booleanValue == false)
                #expect(args["expr"]?.forKeyword(automationCode("PxRA"))?.booleanValue == false)
                return .null()
            case .set:
                let code = Self.code(kind == automationCode("prop") ? field : kind)
                sets.append(code)
                values[key(code)] = args["data"]
                return .null()
            default: throw AppleFailure.invalid
            }
        }
    }

    private static func code(_ code: UInt32) -> String {
        String(decoding: withUnsafeBytes(of: code.bigEndian, Array.init), as: UTF8.self)
    }
}

struct PagesDocumentTests {
    @Test func boundTemplatesRejectChangedChoices() throws {
        let f = try PagesFixture()
        f.sizes["tmpl"] = 21
        let list = try f.session("templates").run { ae in
            try PagesTemplates(ae: ae, generation: f.generation).list(offset: 0)
        }
        #expect(list["next"] == .number(20))
        #expect(list["items"]?.arrayValue?.count == 20)
        let token = try #require(list["items"]?.arrayValue?.first?["id"]?.stringValue)
        try f.session("create").run { ae in
            let doc = try PagesTemplates(ae: ae, generation: f.generation).make(token)
            try ae.confirm(try ae.get(.id, of: doc).text() == doc.id)
        }
        let other = UUID()
        #expect(throws: AppleFailure.conflict) {
            try f.session("create").run { try PagesTemplates(ae: $0, generation: other).make(token) }
        }
        f.templateID = "changed"
        #expect(throws: AppleFailure.conflict) {
            try f.session("create").run { try PagesTemplates(ae: $0, generation: f.generation).make(token) }
        }
    }

    @Test func layoutNeverTouchesBody() throws {
        let f = try PagesFixture()
        f.hasBody = false
        try f.session("inspect").run { ae in
            let doc = try PagesDocument(ae, ae.open(f.copy))
            let result = try doc.inspect(.item, index: 1, offset: 0, version: "rev")
            #expect(result["hasBody"] == .bool(false))
            #expect(result["paragraphs"] == .number(0))
            #expect(result["textItems"] == .number(1) && result["items"] == nil)
            #expect(result["text"] == .string(f.text))
            #expect(result["version"] == .string("rev"))
            #expect(throws: AppleFailure.unsupported) { try doc.textObject(.body, 1) }
            #expect(throws: AppleFailure.conflict) { try doc.textObject(.shape, 2) }
            try ae.confirm(true)
        }
    }

    @Test func bilingualTextAndPageBoundaries() throws {
        let f = try PagesFixture()
        f.text = String(repeating: "中A", count: 2048) + "👩‍💻"
        try f.session("inspect").run { ae in
            let doc = try PagesDocument(ae, ae.open(f.copy))
            let result = try doc.inspect(.body, index: 1, offset: 0, version: "rev")
            #expect(result["next"] == .number(4096))
            #expect(try doc.inspect(.body, index: 1, offset: 4096, version: "rev")["text"] == .string("👩‍💻"))
            #expect(try doc.inspect(.placeholder, index: 1, offset: 0, version: "rev")["tag"] == .string("month"))
            #expect(throws: AppleFailure.conflict) { try doc.inspect(.body, index: 1, offset: 4098, version: "rev") }
            #expect(throws: AppleFailure.conflict) { try doc.textObject(.page, 2) }
            try ae.confirm(true)
        }
    }

    @Test func unsavedChangeStopsCopy() throws {
        let f = try PagesFixture()
        #expect(throws: AppleFailure.unknown) {
            try f.session("savecopy").run { ae in
                let doc = try PagesDocument(ae, ae.open(f.copy))
                f.dirty = true
                try doc.validateUnchanged()
                try ae.save(doc.doc, to: f.output)
            }
        }
        #expect(!f.saved)
    }
}
