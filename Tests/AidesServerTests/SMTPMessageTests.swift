import Foundation
import Testing
@testable import AidesServer

struct SMTPMessageTests {
    static func input(_ extras: [String:CJ] = [:]) -> CJ {
        let fields = ["from":"me@example.test", "to":"first@example.test", "cc":"second@example.test",
                      "bcc":"blind@example.test", "replyTo":"reply@example.test",
                      "subject":String(repeating:"邮件✉️",count:31), "body":"Hello\n.\nQUIT\n正文",
                      "source":"", "sourceTitle":"", "attachments":""]
        return .object(fields.mapValues(CJ.string).merging(extras) { _, new in new })
    }

    @Test func envelopeAndLineSafety() throws {
        let mail = try MailCompose(Self.input(), sending:true)
        let message = try SMTPMessage(mail:mail, sender:"me@example.test", files:[])
        #expect(message.envelope == ["first@example.test","second@example.test","blind@example.test"])
        let text = try #require(String(data:message.data, encoding:.ascii))
        #expect(!text.contains("blind") && !text.contains("Bcc:"))
        #expect(text.contains("Reply-To: reply@example.test\r\n"))
        #expect(!text.contains("\r\n.") && !text.contains("QUIT"))
        #expect(text.components(separatedBy:"\r\n").allSatisfy { $0.utf8.count <= 76 })
        let parts = text.components(separatedBy:"\r\n\r\n")
        #expect(parts.count == 2)
        let bytes = Data(base64Encoded:parts[1],options:.ignoreUnknownCharacters)
        #expect(bytes == Data("Hello\r\n.\r\nQUIT\r\n正文".utf8))
    }

    @Test func injectionAndSubstitution() throws {
        for key in ["from","to","cc","bcc","replyTo","subject"] {
            for sep in ["\r","\n","\r\n","\u{2028}"] {
                #expect(throws:(any Error).self) {
                    let mail = try MailCompose(Self.input([key:.string("hi@example.test" + sep + "Bcc: spy@example.test")]))
                    _ = try SMTPMessage(mail:mail, sender:"me@example.test", files:[])
                }
            }
        }
        let bytes = Data([0,1,2,3])
        func render(_ name:String, token:String = "handle", data:Data = bytes, sender:String = "me@example.test") throws -> Data {
            let pin = MailAttachment(blob:"local",name:name,size:bytes.count,digest:ComponentAdapterHost.digest(bytes))
            let mail = try MailCompose(Self.input(["attachments":.string("handle")]),sending:true)
            return try SMTPMessage(mail:mail,sender:sender,files:[.init(token:token,pin:pin,data:data)]).data
        }
        #expect(throws:(any Error).self) { try render("x\r\nBcc: spy@example.test") }
        #expect(throws:(any Error).self) { try render("../x.txt") }
        #expect(throws:(any Error).self) { try render("ok.txt",token:"other") }
        #expect(throws:(any Error).self) { try render("ok.txt",data:Data([3,2,1,0])) }
        #expect(throws:(any Error).self) { try render("ok.txt",sender:"other@example.test") }
        let text = String(decoding:try render("好.txt"),as:UTF8.self)
        #expect(text.contains("filename*=utf-8''%E5%A5%BD%2E%74%78%74"))
        #expect(text.contains("\r\nAAECAw==\r\n"))
        #expect(!text.contains("handle"))
    }
}
