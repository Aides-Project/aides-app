import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct KeynoteEditingTests {
    typealias D = AutomationDescriptor
    typealias Change = KeynotePlan.Change

    private func position(_ ref: D?, _ kind: AEKind) -> Int? {
        var cursor = ref
        while let object = cursor, object.descriptorType == typeObjectSpecifier {
            if object.forKeyword(automationCode("want"))?.typeCodeValue == automationCode(kind.rawValue),
               let index = object.forKeyword(automationCode("seld")) { return Int(index.int32Value) }
            cursor = object.forKeyword(automationCode("from"))
        }
        return nil
    }

    private func run(_ op: String, _ change: Change, corrupt: Bool = false) throws -> [String] {
        let peer = try KeynotePeer()
        let image = peer.root.appendingPathComponent("insertion.png")
        try Data([1]).write(to: image)
        let extra: [AutomationFile] = [.output(peer.output), .verification(peer.output, AutomationVerification { _ in }),
                                        .image(image)]
        let session = try peer.session(op, extra: extra)
        var titles = op == "create" ? ["Untitled"] : ["A", "B", "C"]
        var note = "", body = "", layout = "Blank", value = ""
        var inserted: AEKind?
        peer.override = { [weak peer] command, args in
            let peer = try #require(peer)
            let ref = args["----"]
            let index = (position(ref, .slide) ?? 1) - 1
            let field = ref?.forKeyword(automationCode("seld"))?.typeCodeValue
            let parent = ref?.forKeyword(automationCode("from"))?.forKeyword(automationCode("seld"))?.typeCodeValue
            let type = args["kocl"]?.typeCodeValue
            switch command {
            case .count:
                if type == automationCode("KnSd") { return try D.aeInteger(titles.count) }
                if let inserted, type == automationCode(inserted.rawValue) { return D(int32: 1) }
            case .make:
                if type == automationCode("docu") { return try D.aeReference(peer.document) }
                if type == automationCode("KnSd") {
                    titles.append("")
                    return try D.aeReference(peer.document.child(.slide, .index(titles.count)))
                }
                let kind: AEKind = type == automationCode("imag") ? .image : .table
                inserted = kind
                return try D.aeReference(peer.document.child(.slide, .index(1)).child(kind, .index(1)))
            case .duplicate, .move:
                let anchor = try #require(position(args["insh"]?.forKeyword(automationCode("kobj")), .slide))
                let title = titles[index]
                if command == .move { titles.remove(at: index) }
                titles.insert(title, at: command == .move && index < anchor ? anchor - 1 : anchor)
                return .null()
            case .chart:
                #expect(args["KCdt"]?.atIndex(1)?.atIndex(1)?.doubleValue == 2)
                #expect(args["KCct"]?.enumCodeValue == automationCode("vbr2"))
                inserted = .chart
                return .null()
            case .get:
                switch field {
                case automationCode("ID  ") where parent == automationCode("Kndt"): return D(string: "theme")
                case automationCode("pDTx") where parent == automationCode("sdbi"): return D(string: body)
                case automationCode("pDTx"): return D(string: titles[index])
                case automationCode("pnam") where parent == automationCode("smas"): return D(string: layout)
                case automationCode("ksnt"): return D(string: note)
                case automationCode("Kbsh"): return D(boolean: !body.isEmpty)
                case automationCode("sipo"): return D.aeList([D(int32: 20), D(int32: 10)])
                case automationCode("sitw") where inserted != nil: return D(int32: 100)
                case automationCode("sith") where inserted != nil: return D(int32: 50)
                case automationCode("NmTr"), automationCode("NmTc"): return D(int32: 1)
                case automationCode("NMCv"): return D(string: value)
                default: break
                }
            case .set:
                switch field {
                case automationCode("pDTx") where parent == automationCode("sdbi"): body = try #require(args["data"]?.stringValue)
                case automationCode("pDTx"): titles[index] = try #require(args["data"]?.stringValue)
                case automationCode("smas"): layout = "Blank"
                case automationCode("ksnt"): note = try #require(args["data"]?.stringValue)
                case automationCode("NMCv"): value = try #require(args["data"]?.stringValue)
                default: break
                }
                return .null()
            case .open where corrupt && args["----"]?.atIndex(1)?.fileURLValue == peer.output:
                titles.reverse()
                note = "Unexpected"
            default: break
            }
            return nil
        }
        let count = try session.run { ae in
            let doc = try op == "create" ? KeynoteDocument.create(ae, theme: "", generation: UUID()) : ae.open(peer.source)
            return try KeynoteDocument(ae, doc).save(change, image: op == "image" ? image : nil, output: peer.output)
        }
        #expect(count == titles.count)
        #expect(peer.changes.suffix(4) == [.save, .close, .open, .close])
        #expect(try Data(contentsOf: peer.source) == peer.contents)
        return titles
    }

    @Test func verifyEveryNativeEditAgainstTheReopenedOutput() throws {
        let content = KeynotePlan.Content(layout: "Blank", title: "新", body: "Body", notes: "Note")
        #expect(try run("create", .create("", content)) == ["新"])
        #expect(try run("savecopy", .save) == ["A", "B", "C"])
        #expect(try run("addslide", .add(content)) == ["A", "B", "C", "新"])
        #expect(try run("duplicate", .duplicate(2, after: 2)) == ["A", "B", "B", "C"])
        #expect(try run("reorder", .move(1, after: 3)) == ["B", "C", "A"])
        #expect(try run("reorder", .move(3, after: 1)) == ["A", "C", "B"])
        #expect(try run("text", .text(2, title: true, "Intro")) == ["A", "Intro", "C"])
        _ = try run("layout", .layout(2, "Blank"))
        _ = try run("notes", .notes(1, "演讲者备注"))
        _ = try run("table", .table(1, [["003"]]))
        _ = try run("chart", .chart(1, .init(type: .bar, rows: ["A"], columns: ["B"], values: [[2]])))
        _ = try run("image", .image(1, .init(x: 20, y: 10, width: 100, height: 50)))
    }

    @Test func missingLayoutOffPageImageOrDifferentReopenedContentCannotSucceed() {
        #expect(throws: AppleFailure.unknown) { try run("layout", .layout(2, "Missing")) }
        #expect(throws: AppleFailure.unknown) { try run("image", .image(1, .init(x: 1000, y: 10, width: 100, height: 50))) }
        #expect(throws: AppleFailure.unknown) { try run("notes", .notes(2, "Expected"), corrupt: true) }
        #expect(throws: AppleFailure.unknown) { try run("reorder", .move(3, after: 1), corrupt: true) }
    }
}
