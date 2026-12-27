#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentEditorDepartureTests {
    @Test func inlineSheetDraftTracksOnlyTypedDataAndTheSavedSection() {
        let title = ComponentJSON.object(["type": .string("input"), "id": .string("title")])
        let note = ComponentJSON.object(["type": .string("multiline"), "id": .string("note")])
        let original = ComponentJSON.object(["title": .string("Initial")])
        var draft = InlineComponentDraft()
        draft.edit(title.updating("type", .string("search")), value: .string("filter"), defaults: original)
        draft.edit(title.updating("action", .string("search")), value: .string("filter"), defaults: original)
        #expect(!draft.dirty)
        draft.edit(title, value: .string("Edit"), defaults: original)
        draft.edit(note, value: .string("保留"), defaults: original)
        #expect(draft.dirty)
        draft.reset([.object(["children": .array([title])])])
        #expect(draft.dirty)
        draft.edit(note, value: .string(""), defaults: original)
        #expect(!draft.dirty)
    }

    @Test func bloggerTracksEditsRelativeToTheOpenedCopy() throws {
        let target = try #require(BloggerEditor.Target(.object(["resource": .string("12"), "id": .string("34")])))
        var editor = BloggerEditor()
        editor.start(target, row: .object(["title": .string("Original"), "body": .string("Body")]))
        #expect(!editor.hasEdits)
        editor.draft.body = "Changed"
        #expect(editor.hasEdits)
        editor.draft.body = "Body"
        #expect(!editor.hasEdits)
        editor.scheduled = true
        #expect(editor.hasEdits)
    }

    @Test func confluenceRetainsOtherDraftsAfterAConfirmedSave() throws {
        let fixture = ConfluenceNativeTests()
        let review = try #require(ConfluenceRequest.preview(resource: fixture.resource, id: "55", mode: "save"))
        let preview = try fixture.form(review, rows: [fixture.item("save")])
        var book = ConfluenceNotebook()
        book.target = "55"
        book.draft = ConfluenceDraft(title: "Title", body: "Text")
        let request = try #require(ConfluenceSelection(preview)?.write(book.draft, now: fixture.now))
        let row = ComponentJSON.object(["id": .string("66"), "title": .string("Title"), "parent": .string("55"),
            "state": .string("draft"), "version": .string("1"), "body": .string("Text")])
        let result = try fixture.form(request, rows: [row])
        let verified = try #require(ConfluenceSelection(result))
        let conflict = try fixture.form(request, rows: [row.updating("body", .string("Other"))])
        book.markSaved(try #require(ConfluenceSelection(conflict)))
        #expect(book.hasEdits)
        book.target = "44"
        #expect(book.hasEdits && book.draft.body.isEmpty)
        book.draft = ConfluenceDraft(body: "Current target")
        book.markSaved(verified)
        #expect(book.hasEdits)
        book.draft = ConfluenceDraft()
        #expect(!book.hasEdits)
        book.target = "55"
        book.draft.body = "Changed since approval"
        book.markSaved(verified)
        #expect(book.hasEdits)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MAIL_REPLY_PACKAGE"] != nil))
    func continuedMailDistinguishesInitialFieldsAttachmentsAndSavedDrafts() throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_MAIL_REPLY_PACKAGE"])
        func read(_ name: String) throws -> ComponentJSON {
            let url = URL(filePath: path).appending(path: name)
            return try JSONDecoder().decode(ComponentJSON.self, from: Data(contentsOf: url))
        }
        let address = "person@example.test"
        let initial = ComponentJSON.object(["from": .string(address), "to": .string("test@example.test"),
            "cc": .string(""), "bcc": .string(""), "replyTo": .string(""), "subject": .string("Subject"),
            "body": .string("Original"), "source": .string("original"), "sourceTitle": .string("Example")])
        let sender = MailReplyDestination(binding: .null, label: "Test")
        let reply = try #require(MailReplyDraft(source: .object(["id": .string(UUID().uuidString)]),
                                                sender: sender, epoch: UUID(), state: initial))
        let identities = ["identities": ComponentJSON.object(["status": .string("ok"), "items": .array([
            .object(["identity": .string("selected"), "from": .string(address)])
        ])])]
        for name in ["smtp", "icloudsmtp"] {
            let tables = try ["en": read("locales/en.json"), "zh-Hans": read("locales/zh-Hans.json")]
            let page = try ComponentPage(read("views/" + name + ".json"), tables: tables, preferences: ["en"])
            let state = try #require(page.content["state"])
            let copy = try #require(reply.opening(page, state: state, data: identities))
            var form = ComponentActionForm(fields: copy)
            #expect(!reply.hasEdits(form, page: page))
            form.fields = copy.updating("attachments", .string("new"))
            #expect(reply.hasEdits(form, page: page))
            form.fields = copy.updating("subject", .string("修改"))
            #expect(reply.hasEdits(form, page: page))
            let draft = try #require(page.action("draft"))
            let payload = try form.begin(draft, row: .null, data: identities, page: page)
            form.result = payload.updating("status", .string("verified"))
                .updating("id", .string("staged")).updating("version", .string("version"))
            #expect(!reply.hasEdits(form, page: page))
            form.fields = copy.updating("subject", .string("Newer"))
            #expect(reply.hasEdits(form, page: page))
        }
    }
}
#endif
