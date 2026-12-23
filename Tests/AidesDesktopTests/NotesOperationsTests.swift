import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct NotesOperationsTests {
    struct Pipeline {
        let f = NotesFixture()
        let m = NotesEvents()
        let scope: NotesScope
        let grant: String
        let id: String

        init(_ actions: Set<String> = ["list", "search", "get", "append", "update", "open", "create"]) throws {
            scope = try NotesSource.enumerate(m.session("selection"), actions: actions, project: f.project)[0].scope
            grant = try f.handles.resource(scope, for: f.call("selectSource"))
            id = try f.handles.handle("n1", for: f.call("list", resource: grant))
        }

        func run(_ operation: String, _ fields: [String: ComponentJSON] = [:]) throws -> ComponentJSON {
            let input = try NotesInput(f.call(operation, fields, resource: grant))
            return try m.session(operation).run {
                try NotesOperations(input: input, scope: scope, handles: f.handles, ae: $0).run()
            }
        }

        func change(_ newText: String) throws -> [String: ComponentJSON] {
            let current = try run("get", ["id": .string(id)])
            return ["id": .string(id), "currentTitle": .string("Meeting"),
                    "revision": try #require(current["revision"]), "text": .string(newText)]
        }
    }

    @Test func browseSearchAndReadNeverLeakSelectorsOrHTML() throws {
        let p = try Pipeline()
        let result = try p.run("list", ["limit": .number(1)])
        #expect(result["next"] == .number(1))
        let first = try #require(result["items"]?.arrayValue?.first)
        #expect(first["title"] == .string("Meeting"))
        #expect(first["id"] != .string("n1") && first["text"] == nil)
        #expect(try p.run("list", ["offset": .number(1)])["items"] == .array([]))
        #expect(try p.run("search", ["query": .string("明天")])["items"]?.arrayValue?.count == 1)
        #expect(try p.run("search", ["query": .string("MEET")])["items"]?.arrayValue?.count == 1)
        #expect(try p.run("search", ["query": .string("not there")])["items"] == .array([]))
        let item = try p.run("get", ["id": try #require(first["id"])])
        #expect(item["text"] == .string("Meeting\n明天") && item["writable"] == .bool(true))
        #expect(item["html"] == nil && item["body"] == nil)
        #expect(p.m.sideEffects == 0)
    }

    @Test func lockedOrMovedNoteIsNotReadOrOpened() throws {
        let p = try Pipeline()
        p.m.locked = true
        #expect(try p.run("list")["items"] == .array([]))
        #expect(try p.run("search", ["query": .string("Meeting")])["items"] == .array([]))
        #expect(throws: AppleFailure.unauthorized) { try p.run("get", ["id": .string(p.id)]) }
        #expect(throws: AppleFailure.unauthorized) {
            try p.run("open", ["id": .string(p.id), "currentTitle": .string("Meeting")])
        }
        p.m.locked = false
        p.m.moved = true
        #expect(throws: AppleFailure.unauthorized) { try p.run("get", ["id": .string(p.id)]) }
        #expect(p.m.contentReads == 0 && p.m.sideEffects == 0)
    }

    @Test func collaborativeFormattedOversizeAndAttachedOriginalsAreReadOnly() throws {
        for kind in ["folder", "shared", "attachment", "long", "table", "checklist", "link", "drawing"] {
            let p = try Pipeline()
            let fields = try p.change("new")
            switch kind {
            case "shared": p.m.shared = true
            case "folder": p.m.sharedFolder = true
            case "attachment": p.m.attachments = 1
            case "long": p.m.text = String(repeating: "会", count: 22_000)
            case "drawing": p.m.text = "Meeting\n\u{fffc}"
            default: p.m.html = "<\(kind)>Meeting\n明天</\(kind)>"
            }
            let detail = try p.run("get", ["id": .string(p.id)])
            #expect(detail["writable"] == .bool(false))
            #expect(detail["truncated"] == .bool(kind == "long"))
            #expect(throws: AppleFailure.unauthorized) { try p.run("append", fields) }
            #expect(throws: AppleFailure.unauthorized) { try p.run("update", fields) }
            #expect(p.m.sideEffects == 0 && p.m.write == nil)
        }
        let p = try Pipeline(["list", "get"])
        #expect(try p.run("get", ["id": .string(p.id)])["writable"] == .bool(false))
        #expect(throws: AppleFailure.revoked) { try p.run("create", ["text": .string("denied")]) }
    }

    @Test func writesAndOpenRequireRealReadback() throws {
        for action in ["create", "append", "update", "open"] {
            let p = try Pipeline()
            let selected = "<img src=x>\n中文 '&'"
            var fields: [String: ComponentJSON] = ["text": .string(selected)]
            let initial = p.m.html
            if action == "open" { fields = ["id": .string(p.id), "currentTitle": .string("Meeting")] }
            if ["update", "append"].contains(action) { fields = try p.change(selected) }
            p.m.nextText = (action == "append" ? p.m.text + "\n" : "") + selected
            let result = try p.run(action, fields)
            #expect(result == .object(["status": .string("verified"), "readBack": .bool(true)]))
            #expect(p.m.sideEffects == 1)
            if action != "open" {
                #expect(p.m.write == (action == "append" ? initial : "") + NotesText.html(selected))
                #expect(p.m.write?.contains("<img") == false)
            }
        }
    }

    @Test func appendPreservesTrailingLineEndingWithAndWithoutAnExplicitEmptyParagraph() throws {
        for explicitBreak in [true, false] {
            let p = try Pipeline()
            p.m.text += "\n"
            if explicitBreak { p.m.html += "<div><br></div>" }
            let original = p.m.html
            let fields = try p.change("新段")
            p.m.nextText = p.m.text + "\n新段"
            let result = try p.run("append", fields)
            #expect(result["readBack"] == .bool(true))
            #expect(p.m.sideEffects == 1)
            #expect(p.m.html.hasPrefix(original))
            #expect(p.m.html == "<div>Meeting</div><div>明天</div><div><br></div><div>新段</div>")
            #expect(try p.run("get", ["id": .string(p.id)])["writable"] == .bool(true))
        }
    }

    @Test func noSessionOrRevokedPermissionNeverDispatchesAnEvent() throws {
        for failure in [AppleFailure.headless, .locked, .unauthorized, .revoked, .timeout] {
            let p = try Pipeline()
            let fields = try p.change("uncommitted")
            for action in ["list", "search", "open", "get", "append", "create", "update"] {
                let input: [String: ComponentJSON] = switch action {
                case "list": [:]
                case "search": ["query": .string("Meeting")]
                case "get": ["id": .string(p.id)]
                case "open": ["id": .string(p.id), "currentTitle": .string("Meeting")]
                case "create": ["text": .string("new")]
                default: fields
                }
                let request = try NotesInput(p.f.call(action, input, resource: p.grant))
                let session = try AutomationSession(target: .notes, operation: action, files: [],
                    notes: p.scope.automation, terms: [], preflight: { _ in throw failure }, transport: { _, _ in
                        Issue.record("Unavailable session reached Apple Events")
                        return .null()
                    })
                #expect(throws: failure) {
                    try session.run {
                        try NotesOperations(input: request, scope: p.scope, handles: p.f.handles, ae: $0).run()
                    }
                }
            }
            #expect(p.m.sideEffects == 0)
            #expect(try p.run("get", ["id": .string(p.id)])["text"] == .string("Meeting\n明天"))
        }
    }

    @Test func movedOrSharedFolderDuringFinalCheckPreventsCreationAndEditing() throws {
        for operation in ["create", "append", "update"] {
            for moved in [false, true] {
                let p = try Pipeline()
                let fields = try operation == "create" ? ["text": .string("New")] : p.change("New")
                p.m.beforeWrite = { [weak events = p.m] in
                    if moved { events?.movedFolder = true } else { events?.sharedFolder = true }
                }
                #expect(throws: AppleFailure.unauthorized) { try p.run(operation, fields) }
                #expect(p.m.sideEffects == 0)
            }
        }
    }

    @Test func sourceOrNoteChangesDuringLastLeaseCheckStopBeforeAnySideEffect() throws {
        for operation in ["create", "open", "append", "update"] {
            for change in ["folder", "title", "text"] {
                if operation == "create" && change != "folder" || operation == "open" && change == "text" { continue }
                let p = try Pipeline()
                let fields: [String: ComponentJSON] = switch operation {
                case "create": ["text": .string("New")]
                case "open": ["id": .string(p.id), "currentTitle": .string("Meeting")]
                default: try p.change("New")
                }
                p.m.beforeWrite = { [weak events = p.m] in
                    switch change {
                    case "folder": events?.folderName = "Reassigned"
                    case "title": events?.title = "Renamed"
                    default: events?.text = "Changed in the same second"
                    }
                }
                #expect(throws: change == "folder" ? AppleFailure.revoked : AppleFailure.conflict) {
                    try p.run(operation, fields)
                }
                #expect(p.m.sideEffects == 0 && p.m.write == nil)
            }
        }
    }

    @Test func conflictsNeverMutateAndAmbiguousEffectsNeverRetry() throws {
        let p = try Pipeline()
        let change = try p.change("edit")
        p.m.modified.addTimeInterval(2)
        #expect(throws: AppleFailure.conflict) { try p.run("update", change) }
        p.m.modified.addTimeInterval(-2)
        p.m.text = "Concurrent"
        p.m.html = "<div>Concurrent</div>"
        #expect(throws: AppleFailure.conflict) { try p.run("append", change) }
        #expect(p.m.sideEffects == 0)
        for condition in ["revoked", "mismatch", "show"] {
            let test = try Pipeline()
            if condition == "show" {
                test.m.wrongShown = true
                #expect(throws: AppleFailure.unknown) {
                    try test.run("open", ["id": .string(test.id), "currentTitle": .string("Meeting")])
                }
            } else {
                test.m.failReadBack = condition == "revoked"
                #expect(throws: AppleFailure.unknown) { try test.run("create", ["text": .string("new")]) }
            }
            #expect(test.m.sideEffects == 1)
        }
    }
}
