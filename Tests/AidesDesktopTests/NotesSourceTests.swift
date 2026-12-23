import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Synthetic replies to the actual typed AutomationSession. Never sends an
/// event to Notes, asks for system consent, or accesses the user's keychain.
final class NotesEvents {
    typealias D = AutomationDescriptor
    let account = AEObject.application.child(.account, .id("account"))
    var folder: AEObject { account.child(.folder, .id("root")) }
    var note: AEObject { folder.child(.note, .id("n1")) }
    var modified = Date(timeIntervalSince1970: 1_700_000_000)
    var text = "Meeting\n明天"
    var html = "<div>Meeting</div><div>明天</div>"
    var title = "Meeting"
    var folderName = "Plans"
    var shared = false
    var sharedFolder = false
    var attachments = 0
    var locked = false
    var siblings = false
    var moved = false
    var movedFolder = false
    var wrongShown = false
    var write: String?
    var nextText: String?
    var contentReads = 0
    var sideEffects = 0
    var failReadBack = false
    var beforeWrite: (() -> Void)?

    func session(_ action: String) throws -> AutomationSession {
        try AutomationSession(target: .notes, operation: action, files: [],
              notes: action == "selection" ? .selection : .folder(account: "account", folder: "root"), terms: [],
              preflight: { [self] force in
                  if force && sideEffects == 0 { beforeWrite?() }
                  if force && sideEffects > 0 && failReadBack { throw AppleFailure.revoked }
              }, transport: reply)
    }

    private func reply(_ action: AutomationCommand, _ values: [String: D]) throws -> D {
        let direct = values["----"]
        let field = direct?.forKeyword(automationCode("seld"))?.typeCodeValue
        let object = direct?.forKeyword(automationCode("from"))
        let kind = object?.forKeyword(automationCode("want"))?.typeCodeValue
        let key = object?.forKeyword(automationCode("seld"))
        let id = key?.stringValue
        if action == .count {
            switch values["kocl"]?.typeCodeValue {
            case automationCode("acct"): return D(int32: 1)
            case automationCode("cfol"):
                let parent = direct?.forKeyword(automationCode("seld"))?.stringValue
                return D(int32: parent == "account" ? (siblings ? 2 : 1) : 0)
            case automationCode("note"): return D(int32: 2)
            case automationCode("atts"): return D(int32: Int32(attachments))
            default: throw AppleFailure.unsupported
            }
        }
        if action == .set || action == .make || action == .show {
            sideEffects += 1
            if action == .show { return try D.aeReference(wrongShown ? folder.child(.note, .id("n2")) : note) }
            write = values["data"]?.stringValue ?? values["prdt"]?.forKeyword(automationCode("body"))?.stringValue
            modified.addTimeInterval(1)
            if let nextText { text = nextText }
            if let write { html = write }
            return action == .make ? try D.aeReference(note) : .null()
        }
        guard action == .get else { throw AppleFailure.unsupported }
        switch kind {
        case automationCode("acct"):
            return D(string: field == automationCode("ID  ") ? "account" : "Work")
        case automationCode("cfol"):
            switch field {
            case automationCode("ID  "): return D(string: key?.int32Value == 2 ? "other" : "root")
            case automationCode("cntr"):
                return try D.aeReference(movedFolder ? AEObject.application.child(.account, .id("other")) : account)
            case automationCode("shrd"): return D(boolean: sharedFolder)
            case automationCode("pnam"): return D(string: folderName)
            default: throw AppleFailure.invalid
            }
        case automationCode("note"):
            switch field {
            case automationCode("ID  "): return D(string: key?.int32Value == 2 || id == "n2" ? "n2" : "n1")
            case automationCode("cntr"): return try D.aeReference(moved ? account.child(.folder, .id("other")) : folder)
            case automationCode("pwpr"): return D(boolean: locked || id == "n2")
            case automationCode("shrd"): return D(boolean: shared)
            case automationCode("asmo"): return D(date: modified)
            case automationCode("pnam"): contentReads += 1; return D(string: title)
            case automationCode("text"): contentReads += 1; return D(string: text)
            case automationCode("body"): contentReads += 1; return D(string: html)
            default: throw AppleFailure.invalid
            }
        default: throw AppleFailure.invalid
        }
    }
}

struct NotesSourceTests {
    @Test func pickerRechecksIdentityAndRestrictsWrites() throws {
        let m = NotesEvents()
        m.siblings = true
        let options = try NotesSource.enumerate(m.session("selection"), actions: ["list"], project: nil)
        #expect(options.count == 2 && options[0].scope != options[1].scope)
        #expect(options[0].label == "Work › Plans" && options[0].label == options[1].label)
        #expect(try options[0].scope.verify(m.session("list")) == options[0])
        m.folderName = "Changed"
        #expect(throws: AppleFailure.revoked) { try options[0].scope.verify(m.session("list")) }
        m.sharedFolder = true
        #expect(throws: AppleFailure.unavailable) {
            try NotesSource.enumerate(m.session("selection"), actions: ["create"], project: nil)
        }
        #expect(m.contentReads == 0)
    }

    @Test func ancestryDoesNotAllowSiblingOrParentNotes() {
        let access = AutomationNotes.folder(account: "account", folder: "sub", ancestors: ["root"])
        let m = NotesEvents()
        #expect(access.permits(m.folder.property(.name), counting: nil))
        #expect(!access.permits(m.folder, counting: .note))
        #expect(!access.permits(m.note.property(.body), counting: nil))
        #expect(!access.permits(m.folder.child(.folder, .id("sibling")), counting: .note))
        #expect(access.permits(m.folder.child(.folder, .id("sub")), counting: .note))
    }

    @Test func lastLeaseChangeCanStillPreventTheWrite() throws {
        for change in ["body", "time", "lock", "share", "attachment"] {
            let m = NotesEvents()
            m.beforeWrite = { [weak m] in
                switch change {
                case "body": m?.html = "changed within one second"
                case "time": m?.modified.addTimeInterval(1)
                case "lock": m?.locked = true
                case "share": m?.shared = true
                default: m?.attachments = 1
                }
            }
            #expect(throws: AppleFailure.self) {
                try m.session("append").run {
                    try $0.replaceNote(m.note, html: "new", expectedHTML: m.html, modified: m.modified)
                }
            }
            #expect(m.sideEffects == 0)
        }
    }
}
