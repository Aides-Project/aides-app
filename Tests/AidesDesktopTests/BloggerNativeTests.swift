import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct BloggerNativeTests {
    typealias J = ComponentJSON
    let fields: J = .object(["resource":.string("12"),"id":.string("34")])
    let new: J = .object(["resource":.string("12"),"id":.string("")])
    let token = String(repeating:"e",count:64)
    let draft = BloggerEditor.TextDraft(title:"Notes",body:"<script>\n$row.body & café",labels:"a, b")
    let now = ContinuousClock.now
    var row: J {
        .object(["id":.string("34"),"author":.string("0003"),"title":.string(draft.title),
                 "labels":.string("a,b"),"body":.string(draft.body),"editable":.bool(true),
                 "updated":.string("2026-02-20T00:00:00Z"),"state":.string("DRAFT")])
    }
    var reply: J {
        .object(["source":.string("blogger"),"resource":.string("12"),"domain":.string("a.blogspot.com"),
                 "status":.string("ok"),"role":.string("AUTHOR"),"author":.string("0003"),
                 "items":.array([row]),"version":.string(token),"preview":.string(draft.preview),"different":.bool(false)])
    }

    func reviewed(_ fields: J, response: J) throws -> BloggerEditor {
        var editor = BloggerEditor()
        editor.start(try #require(BloggerEditor.Target(fields)))
        editor.draft = draft
        editor.zone = "UTC"
        let compareInput = editor.claim("compare",fields:fields,now:now)
        let compare = try #require(compareInput)
        #expect(compare.text("body") == draft.body)
        #expect(compare["version"] == nil && compare["author"] == nil)
        editor.compared(response,fields:fields,now:now)
        editor.confirmed = true
        return editor
    }

    @Test func freshCompareIsSingleUseAndAuthorIsNotANumber() throws {
        var editor = try reviewed(fields,response:reply)
        #expect(editor.action == "publish")
        #expect(editor.claim("edit",fields:fields,now:now) == nil)
        #expect(editor.claim("publish",fields:fields.updating("resource",.string("13")),now:now) == nil)
        #expect(editor.claim("publish",fields:new,now:now) == nil)
        #expect(editor.claim("publish",fields:fields,now:now + .seconds(300)) == nil)
        editor.confirmed = false
        #expect(editor.claim("publish",fields:fields,now:now) == nil)
        editor.confirmed = true
        let requestInput = editor.claim("publish",fields:fields,now:now + .seconds(299))
        let request = try #require(requestInput)
        #expect(request.text("author") == "0003" && request.text("domain") == "a.blogspot.com")
        #expect(request.text("version") == token && request.text("audience") == "public")
        #expect(request["when"] == nil && request.text("zone") == "UTC")
        #expect(editor.claim("publish",fields:fields,now:now) == nil)
        #expect(editor.review == nil && !editor.confirmed && editor.draft.body == draft.body)
        #expect(editor.accept(reply,name:"publish",input:request,fields:fields) == nil)
        let live = row.updating("state",.string("LIVE"))
        #expect(editor.accept(reply.updating("items",.array([live])),name:"publish",input:request,fields:fields) != nil)
        #expect(editor.receipt?.text("state") == "LIVE")
    }

    @Test func changedThenRevertedDraftAndDeliveryInvalidate() throws {
        var editor = try reviewed(fields,response:reply)
        editor.draft.body = draft.body.decomposedStringWithCanonicalMapping
        editor.draft.body = draft.body
        #expect(editor.review == nil && !editor.confirmed)
        editor = try reviewed(fields,response:reply)
        editor.scheduled = true
        #expect(editor.action == nil)
        editor = try reviewed(fields,response:reply)
        editor.zone = "Asia/Tokyo"
        #expect(editor.action == nil)
        editor = try reviewed(fields,response:reply)
        editor.date = Date.now
        #expect(editor.action == nil)
        _ = editor.claim("compare",fields:fields,now:now)
        editor.compared(reply,fields:fields,now:now + .seconds(301))
        #expect(editor.expired && editor.review == nil)
        _ = editor.claim("compare",fields:fields,now:now)
        editor.draft.labels = "a,b"
        editor.compared(reply,fields:fields,now:now)
        #expect(editor.review == nil)
    }

    @Test func failClosedOnUntrustedIdentityOrNonreversibleMarkup() throws {
        for item in [reply.updating("version",nil),reply.updating("source",.string("other")),
                     reply.updating("domain",.string("other.invalid:80")),reply.updating("role",.string("READER")),
                     reply.updating("resource",.string("13")),reply.updating("author",.string("3")),
                     reply.updating("different",.bool(true)),reply.updating("preview",.string("Other")),
                     reply.updating("items",.array([row,row])),
                     reply.updating("items",.array([row.updating("editable",.bool(false))])),
                     reply.updating("items",.array([row.updating("state",.string("LIVE"))])),
                     reply.updating("items",.array([row.updating("id",.string("35"))]))] {
            let editor = try reviewed(fields,response:item)
            #expect(editor.review == nil)
        }
        for bad in ["\u{202e}hidden","\r\n"," ",String(repeating:"长",count:2800)] {
            #expect(!BloggerEditor.TextDraft(title:"a",body:bad).valid)
        }
    }

    @Test func createMustMoveToReadBackIDAndEditCannotPublish() throws {
        var editor = try reviewed(new,response:reply.updating("items",.array([])).updating("different",.bool(true)))
        let createInput = editor.claim("create",fields:new,now:now)
        let create = try #require(createInput)
        #expect(create["id"] == nil && create["audience"] == nil)
        #expect(editor.accept(reply.updating("author",.string("4")),name:"create",input:create,fields:new) == nil)
        #expect(editor.accept(reply,name:"create",input:create,fields:new) == BloggerEditor.Target(fields))
        #expect(editor.claim("compare",fields:new,now:now) == nil)
        let older = row.updating("body",.string("another version"))
        let changed = reply.updating("items",.array([older])).updating("different",.bool(true))
        editor = try reviewed(fields,response:changed)
        #expect(editor.review?.remote == older && editor.draft.body == draft.body)
        #expect(editor.claim("publish",fields:fields,now:now) == nil)
        let editInput = editor.claim("edit",fields:fields,now:now)
        let edit = try #require(editInput)
        #expect(edit.fieldID == "34" && edit["zone"] == nil)
        #expect(editor.accept(changed,name:"edit",input:edit,fields:fields) == nil)
        #expect(editor.accept(reply,name:"edit",input:edit,fields:fields) != nil)
    }

    @Test func daylightSavingAndReadback() throws {
        var editor = try reviewed(fields,response:reply)
        editor.scheduled = true
        editor.zone = "America/New_York"
        let first = try #require(ISO8601DateFormatter().date(from:"2030-11-03T05:30:00Z"))
        editor.date = first
        #expect(editor.timestamp == "2030-11-03T01:30:00-04:00")
        editor.date = first.addingTimeInterval(3600)
        #expect(editor.timestamp == "2030-11-03T01:30:00-05:00")
        _ = editor.claim("compare",fields:fields,now:now)
        editor.compared(reply,fields:fields,now:now)
        editor.confirmed = true
        #expect(editor.claim("schedule",fields:fields,now:now,wall:editor.date) == nil)
        let sendInput = editor.claim("schedule",fields:fields,now:now,wall:first)
        let send = try #require(sendInput)
        let scheduled = row.updating("state",.string("SCHEDULED")).updating("published",.string("2030-11-03T05:30:00Z"))
        #expect(editor.accept(reply.updating("items",.array([scheduled])),name:"schedule",input:send,fields:fields) == nil)
        let correct = scheduled.updating("published",.string("2030-11-03T06:30:00Z"))
        #expect(editor.accept(reply.updating("items",.array([correct])),name:"schedule",input:send,fields:fields) != nil)
        #expect(editor.receipt?.text("state") == "SCHEDULED")
    }
}
