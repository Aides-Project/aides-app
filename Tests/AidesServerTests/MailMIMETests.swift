import Foundation
import Testing
@testable import AidesServer

struct MailMIMETests {
    @Test func safeRoundTrip() throws {
        let bytes = Data([0,1,2,3])
        let file = MailAttachment(blob:"local",name:"附件.txt",size:bytes.count,digest:ComponentAdapterHost.digest(bytes))
        let mail = try MailCompose(SMTPMessageTests.input(["attachments":.string("handle")]),sending:true)
        let raw = try SMTPMessage(mail:mail,sender:"me@example.test",files:[.init(token:"handle",pin:file,data:bytes)]).data
        let parsed = try MailMIME(raw)
        #expect(parsed.files.isEmpty)
        #expect(MailHeaders.decoded(parsed.headers["subject"]) == mail.fields["subject"])
        #expect(try parsed.headers.addresses("bcc").isEmpty)
        #expect(try String(decoding:parsed.body().0,as:UTF8.self) == mail.fields["body"])
        let parts = try MailMIME(raw,attachments:true)
        #expect(parts.files.count == 1)
        #expect(parts.files.first?.bytes == bytes && parts.files.first?.name == file.name)
    }

    @Test func untrustedParts() throws {
        func mixed(_ body:String) -> String {
            "Content-Type: multipart/mixed; boundary=x\r\n\r\n--x\r\n" + body + "\r\n--x--\r\n"
        }
        let body = "Content-Transfer-Encoding: quoted-printable\r\n\r\nsafe=20text"
        let attachment = "Content-Disposition: attachment; filename*=utf-8''..%2Fsecret.txt\r\n\r\nSECRET"
        let mixedBytes = Data(mixed(body + "\r\n--x\r\n" + attachment).utf8)
        #expect(try MailMIME(mixedBytes).body().0 == Data("safe text".utf8))
        #expect(throws:(any Error).self) { try MailMIME(mixedBytes,attachments:true) }
        #expect(throws:(any Error).self) { try MailMIME(Data(mixed(attachment).utf8)).body() }
        #expect(throws:(any Error).self) { try MailMIME(Data("Subject: a\r\nSubject: b\r\n\r\nbad".utf8)) }
        #expect(throws:(any Error).self) {
            try MailMIME(Data(mixed(Array(repeating:body,count:128).joined(separator:"\r\n--x\r\n")).utf8))
        }
        var nested = body
        for i in 1...17 {
            nested = "Content-Type: multipart/mixed; boundary=b\(i)\r\n\r\n--b\(i)\r\n\(nested)\r\n--b\(i)--\r\n"
        }
        #expect(throws:(any Error).self) { try MailMIME(Data(nested.utf8)) }
    }
}
