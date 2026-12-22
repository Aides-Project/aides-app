import AidesCore
import Testing
@testable import AidesServer

struct FastmailAttachmentTests {
    @Test func limitsBeforeDownload() throws {
        func part(_ size:Int, _ name:String = "readme.txt", _ blob:String = "blob") -> CJ {
            .object(["name":.string(name),"blobId":.string(blob),"size":.int(size)])
        }
        func parse(_ rows:[CJ]) throws -> [FastmailPart] {
            try FastmailPart.parts(.object(["attachments":.array(rows)]))
        }
        #expect(try parse([part(8 << 20),part(0)]).count == 2)
        #expect(try parse([]).isEmpty)
        for files in [[part(-1)],[part(8 << 20),part(1)],Array(repeating:part(0),count:6)] {
            #expect(throws:ComponentAdapterError.limit) { try parse(files) }
        }
        for file in [part(1,"../bad.txt"),part(1,"open.command"),part(1,"a.txt","https://evil.invalid"),
                     part(1,"safe.txt",".."),part(1,"pic.html")] {
            #expect(throws:ComponentAdapterError.invalid) { try parse([file]) }
        }
    }
}
