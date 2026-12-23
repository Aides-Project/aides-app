import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Exercise the real event builder against an isolated transport. This
/// fixture never launches Keynote or interrogates Automation permissions.
final class KeynotePeer {
    typealias D = AutomationDescriptor
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    var source: URL { root.appendingPathComponent("source.key") }
    var output: URL { root.appendingPathComponent("saved.key") }
    let contents = Data([0x50, 0x4b, 3, 4, 1])
    var path: URL?
    var id = "original"
    var document: AEObject { .application.child(.document, .id(id)) }
    var playing = false, autoplay = false, dirty = false, hidden = false
    var notes = "Private", noteReads = 0, page = 1, otherWindows = 0
    var changes = [AutomationCommand]()
    var override: ((AutomationCommand, [String: D]) throws -> D?)?

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try contents.write(to: source)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func session(_ op: String, prior: AutomationSession? = nil, extra: [AutomationFile] = []) throws -> AutomationSession {
        let files: [AutomationFile] = prior == nil ? [.document(source)] + extra : []
        let terms: Set<String> = ["KnSd", "KnMs", "Knth", "NmTb", "imag", "shct", "NmCl", "NMRw", "ctxt",
                                  "pie2", "lin2", "vbr2", "Kpdf", "Kimg", "Kppt", "KxRC", "Kxps", "Kxif", "Kxpw"]
        return try AutomationSession(target: .keynote, operation: op, files: files, notes: nil, terms: terms,
                                     presenting: prior?.presenting, presentingCopy: prior?.presentationCopy,
                                     preflight: { _ in }, transport: send)
    }

    func send(_ op: AutomationCommand, _ args: [String: D]) throws -> D {
        if op.changesState { changes.append(op) }
        if let result = try override?(op, args) { return result }
        let ref = args["----"]
        switch op {
        case .count:
            switch args["kocl"]?.typeCodeValue {
            case automationCode("docu"): return try D.aeInteger((path == nil ? 0 : 1) + otherWindows)
            case automationCode("KnSd"): return D(int32: 2)
            case automationCode("KnMs"), automationCode("Knth"): return D(int32: 1)
            default: return D(int32: 0)
            }
        case .open:
            path = try #require(ref?.atIndex(1)?.fileURLValue)
            if path == output { id = "reopened" }
            return try D.aeReference(document)
        case .get:
            switch ref?.forKeyword(automationCode("seld"))?.typeCodeValue {
            case automationCode("ID  "): return D(string: id)
            case automationCode("file"): return D(fileURL: try #require(path))
            case automationCode("imod"): return D(boolean: dirty)
            case automationCode("pwpt"), automationCode("Kbsh"): return D(boolean: false)
            case automationCode("Ktsh"): return D(boolean: true)
            case automationCode("Plng"): return D(boolean: playing)
            case automationCode("aupy"): return D(boolean: autoplay)
            case automationCode("Kskp"): return D(boolean: hidden)
            case automationCode("KSdN"): return try D.aeInteger(page)
            case automationCode("pnam"): return D(string: "Blank")
            case automationCode("pDTx"): return D(string: "Title")
            case automationCode("ksnt"): noteReads += 1; return D(string: notes)
            case automationCode("sitw"): return D(int32: 1024)
            case automationCode("sith"): return D(int32: 768)
            default: throw AppleFailure.invalid
            }
        case .start: playing = true
        case .next: page += 1
        case .previous: page -= 1
        case .stop: playing = false
        case .save:
            try contents.write(to: output, options: .withoutOverwriting)
            path = output
        case .close: path = nil
        case .exists: return D(boolean: path != nil)
        default: throw AppleFailure.invalid
        }
        return .null()
    }
}

struct KeynoteDocumentTests {
    @Test func themeReferencesAreOpaqueAndScoped() throws {
        let peer = try KeynotePeer()
        let generation = UUID()
        func theme(_ id: UUID) throws -> String {
            let result = try peer.session("templates").run { try KeynoteDocument.themes($0, generation: id, offset: 0) }
            return try #require(result["items"]?.arrayValue?.first?["id"]?.stringValue)
        }
        let value = try theme(generation)
        #expect(value != peer.id)
        #expect(try value == theme(generation))
        #expect(try value != theme(UUID()))
        #expect(throws: AppleFailure.conflict) {
            try peer.session("create").run { try KeynoteDocument.create($0, theme: value, generation: UUID()) }
        }
        #expect(peer.changes.isEmpty)
    }

    @Test func chosenThemeMustMatchTheCreatedDocument() throws {
        for changed in [false, true] {
            let peer = try KeynotePeer()
            let generation = UUID()
            let list = try peer.session("templates").run { try KeynoteDocument.themes($0, generation: generation, offset: 0) }
            let id = try #require(list["items"]?.arrayValue?.first?["id"]?.stringValue)
            peer.override = { [weak peer] command, args in
                guard command == .make else { return nil }
                let peer = try #require(peer)
                let theme = try #require(args["prdt"]?.forKeyword(automationCode("Kndt")))
                #expect(try AEReply(descriptor: theme).selector(.theme) == .id(peer.id))
                if changed { peer.id = "unexpected" }
                return try AutomationDescriptor.aeReference(peer.document)
            }
            let create = try peer.session("create")
            func run() throws -> AEObject {
                try create.run { ae in
                    let result = try KeynoteDocument.create(ae, theme: id, generation: generation)
                    try ae.confirm(try ae.get(.id, of: result).text() == peer.id)
                    return result
                }
            }
            if changed { #expect(throws: AppleFailure.unknown) { try run() } }
            else { #expect(try run() == peer.document) }
            #expect(peer.changes == [.make])
        }
    }

    @Test func notesOnlyReadOnExplicitRequest() throws {
        for notes in [true, false] {
            let peer = try KeynotePeer()
            let result = try peer.session("inspect").run { ae in
                try KeynoteDocument(ae, ae.open(peer.source)).inspect(1, notes: notes, version: "pin")
            }
            #expect(result["notes"] == (notes ? .string("Private") : nil))
            #expect(peer.noteReads == (notes ? 1 : 0))
            #expect(result["layouts"] == .array([.string("Blank")]))
            #expect(result["title"] == .string("Title"))
            #expect(result["body"] == .string(""))
            #expect(peer.changes == [.open, .close])
        }
    }

    private func start(_ peer: KeynotePeer) throws -> AutomationSession {
        let session = try peer.session("present")
        let receipt = try session.run { ae in try KeynoteDocument(ae, ae.open(peer.source)).present(1) }
        #expect(receipt["status"] == .string("playing"))
        return session
    }

    @Test func eachPlaybackStepRequiresTheSameUnchangedCopy() throws {
        let peer = try KeynotePeer()
        var session = try start(peer)
        for action in [AEShow.next, .previous, .stop] {
            session = try peer.session(action.rawValue, prior: session)
            let result = try session.run { try KeynoteDocument.control($0, action) }
            #expect(result["status"] == .string(action == .stop ? "stopped" : "playing"))
            #expect(result["slide"] == (action == .stop ? nil : .number(Double(peer.page))))
        }
        #expect(peer.changes == [.open, .start, .next, .previous, .stop])
        #expect(session.presenting == nil)
    }

    @Test func aLostStartReceiptDoesNotRepeatTheForegroundCommand() throws {
        let peer = try KeynotePeer()
        peer.override = { command, _ in
            if command == .start { throw AppleFailure.timeout }
            return nil
        }
        let session = try peer.session("present")
        func run() throws -> ComponentJSON {
            try session.run { ae in try KeynoteDocument(ae, ae.open(peer.source)).present(1) }
        }
        #expect(throws: AppleFailure.unknown) { try run() }
        #expect(throws: AppleFailure.revoked) { try run() }
        #expect(peer.changes == [.open, .start])
    }

    @Test func rejectHiddenAutoPlayingAmbiguousAndReplacedShows() throws {
        for flag in ["hidden", "auto", "other"] {
            let peer = try KeynotePeer()
            peer.hidden = flag == "hidden"
            peer.autoplay = flag == "auto"
            peer.otherWindows = flag == "other" ? 1 : 0
            #expect(throws: AppleFailure.unknown) { try start(peer) }
            #expect(peer.changes == [.open])
        }
        let peer = try KeynotePeer()
        let prior = try start(peer)
        try peer.contents.write(to: peer.source, options: .atomic)
        #expect(throws: AppleFailure.conflict) {
            try peer.session("next", prior: prior).run { try KeynoteDocument.control($0, .next) }
        }
        #expect(peer.changes == [.open, .start])
    }
}
