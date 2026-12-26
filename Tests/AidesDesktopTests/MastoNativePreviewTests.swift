import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct MastoNativePreviewTests {
    let body = "Café @you@books.example · @me https://books.example/@a/42 #AI"
    let key = UUID().uuidString
    let time = Date(timeIntervalSince1970:1_700_000_000)
    var input: ComponentJSON {
        .object(["resource":.string("mastodon.example.org.12"), "body":.string(body), "language":.string("fr"),
                 "visibility":.string("private"), "warning":.string("Coffee"), "authorship":.string("assisted")])
    }
    var row: ComponentJSON {
        input.updating("id",.string("preview")).updating("author",.string("@me@example.org"))
            .updating("mentions",.string("@you@books.example @me")).updating("rules",.string("Be kind"))
            .updating("limit",.number(500)).updating("count",.number(86)).updating("review",.string(key))
    }
    func make(_ value: ComponentJSON) -> MastoNativePreview? {
        MastoNativePreview(input:input,row:value,instance:"example.org",started:time)
    }

    @Test func exactDraftAndWindow() throws {
        let preview = try #require(make(row))
        let value = try #require(preview.submission(input,now:time.addingTimeInterval(299)))
        #expect(value == input.updating("review",.string(key)).updating("mentions",.string("@you@books.example @me")))
        for seconds in [-1,300,7200] {
            #expect(preview.submission(input,now:time.addingTimeInterval(Double(seconds))) == nil)
        }
        for field in MastoNativeAccess.fields["post"] ?? [] {
            #expect(preview.submission(input.updating(field,.string("changed")),now:time) == nil)
        }
        // Swift String equality permits normalization. Posting must preserve bytes.
        let normalized = input.updating("body",.string(body.decomposedStringWithCanonicalMapping))
        #expect(normalized == input)
        #expect(preview.submission(normalized,now:time) == nil)
    }

    @Test func invalidPreview() {
        for (field, value) in ["author":"@me@other.example","review":"fake","body":"changed","warning":"another",
            "language":"en","visibility":"public","mentions":"@me @you@books.example"] {
            #expect(make(row.updating(field,.string(value))) == nil)
        }
        #expect(make(row.updating("count",.number(501))) == nil)
        #expect(make(row.updating("mentions",.string("none"))) == nil)
        #expect(MastoNativePreview.recipients("person@example.org") == nil)
        #expect(MastoNativePreview.recipients("＠name") == nil)
        #expect(MastoNativePreview.recipients("https://example.org/?q=@hidden") == nil)
        #expect(MastoNativePreview.recipients("文字（@name）") == "@name")
        #expect(MastoNativePreview.recipients("https://example.org/@user/1") == "none")
    }
}
