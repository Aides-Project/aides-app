import AidesCore
import Testing
@testable import AidesServer

struct MailComposeTests {
    func template(_ mode: String) throws -> MailCompose {
        try MailCompose.template(mode: mode, from:"me@example.net", sender:["origin@example.net"],
            reply:["reply@example.net"], to:["me@example.net","ally@example.net"], cc:["ALLY@example.net","copy@example.net"],
            subject:"Meet", text:"Hello\nbody", source:"ref", title:"source")
    }

    @Test func replyTargets() throws {
        let all = try template("replyAll")
        #expect(all.fields["to"] == "reply@example.net")
        #expect(all.fields["cc"] == "ally@example.net, copy@example.net")
        #expect(all.fields["bcc"] == "")
        #expect(all.fields["body"] == "\n\nsource\n> Hello\n> body")
        #expect(try template("reply").fields["cc"] == "")
        #expect(try template("forward").fields["to"] == "")
        #expect(throws: ComponentAdapterError.invalid) { try MailCompose(.object(template("forward").json), sending:true) }
    }

    @Test func rejectHiddenRecipients() throws {
        for value in ["q@example.net\r\nBcc:b@example.net", "q@example.net\u{2028}x", "x@evil.test,", "a..b@x.test",
                      "display <a@x.test>", "x@example.net;z@e.com", "foo@evil.test\u{202e}"] {
            #expect(throws: ComponentAdapterError.invalid) { try MailCompose.address(value) }
        }
        for key in ["subject","cc","sourceTitle","replyTo"] {
            var fields = try template("reply").json
            fields[key] = .string("test\nX: evil")
            #expect(throws: ComponentAdapterError.invalid) { try MailCompose(.object(fields)) }
        }
        var fields = try template("replyAll").json
        fields["bcc"] = .string("ALLY@example.net")
        #expect(throws: ComponentAdapterError.invalid) { try MailCompose(.object(fields)) }
    }

    @Test func review() throws {
        var fields = try template("replyAll").json
        fields["bcc"] = .string("hidden@example.net")
        fields["attachments"] = .string("token")
        let mail = try MailCompose(.object(fields), sending:true)
        #expect(throws: ComponentAdapterError.denied) { try mail.review(identity:"Me",files:[]) }
        let review = try mail.review(identity:"Me",files:[.init(blob:"id",name:"test.txt",size:10,digest:"sample")])
        #expect(review.contains("Bcc: hidden@example.net"))
        #expect(review.contains("test.txt (10 bytes) · SHA-256 sample"))
        #expect(review.hasSuffix("> body"))
    }
}

extension MailComposeTests {
    @Test func offlineCAS() throws {
        var storage = MailStorage()
        var fields = try template("reply").json
        fields["from"] = .string("")
        fields["local"] = .string("")
        fields["revision"] = .string("")
        let pin = try storage.save(.object(fields), scope:"area-a")
        #expect(try storage.read(.object([:]),scope:"area-b",list:true)["items"] == .array([]))
        #expect(throws: ComponentAdapterError.conflict) {
            try storage.read(pin,scope:"area-b",list:false)
        }
        fields["local"] = pin["local"]
        fields["revision"] = pin["revision"]
        fields["body"] = .string("updated")
        let next = try storage.save(.object(fields),scope:"area-a")
        #expect(throws: ComponentAdapterError.conflict) {
            try storage.save(.object(fields),scope:"area-a")
        }
        #expect(try storage.read(next,scope:"area-a",list:false)["body"] == .string("updated"))
    }
}
