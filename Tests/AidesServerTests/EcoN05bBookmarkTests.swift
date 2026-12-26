import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN05bBookmarkTests {
    @Test(arguments: ["0","-1","-99","00","01","1 ","+5","12/3","1.2","9007199254740992"])
    func positiveIDsOnly(_ id: String) {
        #expect(throws: ComponentAdapterError.invalid) { try RaindropValues.identifier(id) }
    }

    @Test(arguments: ["javascript:alert(1)", "file:///private", "http://example.org", "https://user@example.org",
                      "https://[::1]/", "https://127.0.0.1", "https://local.home", "https://example.org:99",
                      "https://example.org/?access_token=x", "https://example.org/#token=x",
                      "https://example.org/%0aX", "https://example.org/?%73ig=x"])
    func disallowUnsafeSaves(_ raw: String) {
        #expect(throws: ComponentAdapterError.invalid) { try RaindropValues.link(raw, saving: true) }
    }

    @Test func preserveURLAndTagIntent() throws {
        let address = "https://example.org/ref?a=1&a=2#part2"
        #expect(try RaindropValues.link(address, saving: true) == address)
        #expect(try RaindropValues.tags("") == [])
        #expect(try RaindropValues.tags("x, 中文") == ["x", "中文"])
        for value in [",","  ","a,A","1,,2","a\nb"] {
            #expect(throws: ComponentAdapterError.invalid) { try RaindropValues.tags(value) }
        }
    }

    @Test func bindVersionsToGenerationMembershipAndContent() throws {
        let generation = UUID()
        let row: CJ = .object(["_id":.int(9),"collection":.object(["$id":.int(42)]),
            "link":.string("https://example.org/one#first"),"title":.string("Reading"),
            "lastUpdate":.string("2026-01-01T00:00:00.000Z"),"tags":.array([.string("x")]),
            "note":.string("private"),"highlights":.array([.string("sensitive")])])
        let item = try RaindropBookmark(row,collection:42,generation:generation)
        #expect(item.projection["note"] == nil && item.projection["highlights"] == nil)
        #expect(throws: ComponentAdapterError.denied) { try RaindropBookmark(row,collection:43,generation:generation) }
        #expect(try RaindropBookmark(row,collection:42,generation:UUID()).version != item.version)
        var fields = try #require(row.objectValue)
        fields["link"] = .string("https://example.org/one#second")
        #expect(try RaindropBookmark(.object(fields),collection:42,generation:generation).version != item.version)
        fields["tags"] = .array([.string("one,two")])
        #expect(throws: ComponentAdapterError.invalid) { try RaindropBookmark(.object(fields),collection:42,generation:generation) }
    }
}
