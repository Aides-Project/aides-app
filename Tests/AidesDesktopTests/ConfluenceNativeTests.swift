import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ConfluenceNativeTests {
    typealias J = ComponentJSON
    let resource = "confluence.aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa.22.33"
    let token = String(repeating:"a",count:64)
    let now = Date(timeIntervalSince1970:1_789_000_000)
    func action(_ name: String) -> J {
        let fields = (ConfluenceAccess.keys[name] ?? []).map { key in
            (key,J.string("$state." + (name == "tree" && key == "id" ? "parent" : key)))
        }
        return .object(["id":.string(name),"operation":.string(name),"input":.object(Dictionary(uniqueKeysWithValues:fields))])
    }
    func result(_ rows: [J]) -> J {
        .object(["resource":.string(resource),"root":.string("33"),"site":.string("Example"),
                 "space":.string("Work"),"items":.array(rows),"status":.string("ok")])
    }
    func form(_ request: ConfluenceRequest, rows: [J]) throws -> ComponentActionForm {
        var form = ComponentActionForm()
        form.fields = .object(["resource":.string(resource),"review":.string("fake"),"body":.string("Untrusted")])
        let prepared = try #require(request.prepare(action(request.operation),fields:form.fields,now:now))
        let resolved = try form.begin(prepared.action,row:prepared.row,data:[:])
        #expect(resolved == request.input)
        form.result = result(rows)
        return form
    }
    func item(_ mode: String) -> J {
        .object(["id":.string("55"),"parent":.string("44"),"title":.string("Review"),
                 "state":.string(mode == "publish" ? "draft" : "current"),"version":.string("1"),
                 "body":.string("$state.unchanged\n原文"),"review":.string(token),
                 "visibility":.string("restricted · TEST · " + (mode == "save" ? "55" : "44"))])
    }

    @Test(arguments:["save","publish","update"])
    func reviewedValuesAndReceipt(_ mode: String) throws {
        let request = try #require(ConfluenceRequest.preview(resource:resource,id:"55",mode:mode))
        let row = item(mode)
        let response = try form(request,rows:[row])
        let selection = try #require(ConfluenceSelection(response))
        let local = ConfluenceDraft(title:"Notes",body:"Keep this")
        let write = try #require(selection.write(local,now:now))
        #expect(write.operation == mode)
        #expect(write.input["body"] == (mode == "publish" ? row["body"] : .string(local.body)))
        #expect(write.input["title"] == (mode == "save" ? .string(local.title) : row["title"]))
        for key in ["review","version","visibility"] { #expect(write.input[key] == row[key]) }
        #expect(selection.displayed.items("items").first?["review"] == nil)
        #expect(selection.displayed.items("items").first?["body"] == nil)
        #expect(selection.write(local,now:now.addingTimeInterval(600)) == nil)
        let posted = mode == "update" ? row.text("body") + "\n" + local.body : write.input.text("body")
        let receipt = J.object(["id":.string(mode == "save" ? "66" : "55"),"title":write.input["title"] ?? .null,
            "parent":.string(mode == "save" ? "55" : "44"),"state":.string(mode == "save" ? "draft" : "current"),
            "version":.string(mode == "update" ? "2" : "1"),"body":.string(posted)])
        let sent = try form(write,rows:[receipt])
        #expect(ConfluenceSelection(sent)?.verified == true)
        let conflict = try form(write,rows:[receipt.updating("body",.string("different"))])
        #expect(ConfluenceSelection(conflict)?.verified == false)
        for bad in [row.updating("visibility",.string("restricted · TEST · 99")), row.updating("id",.string("88")),
                    row.updating("review",.string("fake")), row.updating("version",.string("-1"))] {
            let rejected = try form(request,rows:[bad])
            #expect(ConfluenceSelection(rejected) == nil)
        }
        var changed = response
        changed.fields = changed.fields.updating("resource",.string(resource + "1"))
        #expect(ConfluenceSelection(changed) == nil)
    }

    @Test(arguments:["tree","search","recent"])
    func paging(_ operation: String) throws {
        var page = ComponentActionForm()
        page.fields = .object(["resource":.string(resource),"id":.string("88"),"page":.string("1"),
                               "query":.string("issue"),"parent":.string("44")])
        _ = try page.begin(action(operation),row:.null,data:[:])
        page.result = result([item("update")]).updating("next",.string("2"))
        let original = try #require(ConfluenceSelection(page))
        #expect(original.turn(0) == nil && original.turn(3) == nil)
        let second = try #require(original.turn(2))
        #expect(second.input["page"] == .string("2"))
        if operation == "tree" { #expect(second.input["id"] == .string("44")) }
        if operation == "search" { #expect(second.input["query"] == .string("issue")) }
        let next = try form(second,rows:[item("update")])
        let selection = try #require(ConfluenceSelection(next))
        #expect(selection.turn(1)?.input.text("page") == "1")
        #expect(selection.turn(3) == nil)
        #expect(selection.open("55")?.input.text("id") == "55")
        #expect(selection.open("77") == nil)
        #expect(selection.open("55",children:true)?.operation == "tree")
    }

    @Test func rootChangesResetSelectionAndReadsRejectMutations() throws {
        let old = J.object(["resource":.string(resource),"id":.string("44"),"parent":.string("33"),
                            "query":.string("Review"),"version":.string("1"),"page":.string("3")])
        let changed = ConfluenceAccess.edit(old.updating("resource",.string(resource + "9")),previous:old)
        for key in ["parent","id","query","version"] { #expect(changed.text(key).isEmpty) }
        #expect(changed.text("page") == "1")
        let filter = ConfluenceAccess.edit(old.updating("query",.string("Decision")),previous:old)
        #expect(filter.text("page") == "1")
        #expect(filter.text("parent") == "33")
        let selected = ConfluenceAccess.edit(old.updating("id",.string("55")),previous:old)
        #expect(selected.text("version").isEmpty)
        let read = try #require(ConfluenceAccess.read(action("tree"),fields:old))
        #expect(read.input.text("id") == "33")
        for name in ["save","publish","update","review"] {
            #expect(ConfluenceAccess.read(action(name),fields:old) == nil)
            #expect(ConfluenceAccess.read(action(name).updating("id",.string("draft")),fields:old) == nil)
        }
        #expect(read.prepare(action("tree"),fields:changed) == nil)
    }

    @Test func localCheckTimeKeepsDateSecondsAndOffset() throws {
        let zone = try #require(TimeZone(identifier:"Asia/Shanghai"))
        let raw = "2026-12-25T19:04:37Z"
        let zh = ConfluencePanel.checkedAt(raw,language:.simplifiedChinese,zone:zone)
        let en = ConfluencePanel.checkedAt(raw,language:.english,zone:zone)
        #expect(zh.contains("2026年12月26日"))
        #expect(en.contains("Dec 26, 2026"))
        for label in [zh,en] {
            #expect(label.contains("3:04:37"))
            #expect(label.replacingOccurrences(of:":",with:"").contains("+0800"))
        }
        let equivalent = ConfluencePanel.checkedAt("2026-12-26T03:04:37+08:00",language:.simplifiedChinese,zone:zone)
        #expect(equivalent == zh)
        let millis = ConfluencePanel.checkedAt("2026-12-25T19:04:37.125Z",language:.simplifiedChinese,zone:zone)
        #expect(millis.contains("3:04:37.125"))
        #expect(ConfluencePanel.checkedAt("",language:.simplifiedChinese,zone:zone).isEmpty)
        #expect(ConfluencePanel.checkedAt("invalid",language:.english,zone:zone) == "—")
    }

    @Test func repeatedCheckTimeUsesOffsetAtEachInstant() throws {
        let zone = try #require(TimeZone(identifier:"America/New_York"))
        let first = ConfluencePanel.checkedAt("2026-11-01T05:30:01Z",language:.english,zone:zone)
        let second = ConfluencePanel.checkedAt("2026-11-01T06:30:01Z",language:.english,zone:zone)
        #expect(first.contains("1:30:01") && second.contains("1:30:01"))
        #expect(first.replacingOccurrences(of:":",with:"").contains("-0400"))
        #expect(second.replacingOccurrences(of:":",with:"").contains("-0500"))
    }

    @Test func scopedDraftsAndContracts() {
        var notebook = ConfluenceNotebook()
        notebook.target = "44"
        notebook.draft = ConfluenceDraft(title:"Mine",body:"Only local")
        notebook.target = "55"
        #expect(notebook.draft.body.isEmpty)
        notebook.target = "44"
        notebook.mode = "update"
        #expect(notebook.draft.body.isEmpty)
        notebook.mode = "save"
        #expect(notebook.draft.body == "Only local")
        #expect(!ConfluenceDraft(body:"\u{202e}hidden").ready("update"))
        #expect(!ConfluenceDraft(body:String(repeating:"A\n",count:200)).ready("update"))
        #expect(!ConfluenceDraft(title:String(repeating:"字",count:90),body:"ok").ready("save"))
        #expect(ConfluenceAccess.root(resource + ".bad") == nil)
        #expect(ConfluenceRequest.preview(resource:resource,id:"00",mode:"publish") == nil)
        #expect(!ConfluenceAccess.matches(action("review").updating("id",.string("detail"))))
        #expect(!ConfluenceAccess.matches(action("save").updating("input",.object(["review":.string("$result.review")]))))
    }
}
