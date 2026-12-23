import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct StandardOAuthBindingTests {
    @Test func fixedSelectorAndFreshPermission() throws {
        let installation = UUID().uuidString
        let definition = try JSONDecoder().decode(ComponentJSON.self,from:Data(#"""
        {"connections":[{"id":"example","origin":"https://api.example.org"}],
        "operations":[{"id":"items","execution":{"adapter":"host","version":1,"capability":"service","action":"read","profile":{"id":"oauth.example"}},
        "connection":"example","resources":["service"],"effects":["read","outbound"],"availability":["view"]}]}
        """#.utf8))
        let service = try #require(StandardOAuthBinding(connector:definition,entry:"example",installation:installation))
        #expect(StandardOAuthBinding(connector:definition,entry:"other",installation:installation) == nil)
        let account = ComponentJSON.object(["id":.string(UUID().uuidString),"installation":.string(installation),
            "method":.string("oauth"),"entry":.string("example"),"declaration":.string("example"),
            "origin":.string("https://api.example.org"),"scopes":.array([.string("read")])])
        let draft = ComponentJSON.object(["installation":.string(installation),"entry":.string("example"),
            "resources":.array([.string("forged")]),"eligible":.bool(true)])
        let selected = service.selecting(account.fieldID,in:draft)
        #expect(selected.strings("resources") == ["example"] && !selected.flag("eligible"))
        #expect(!service.valid(selected,account:account))
        let authorized = selected.updating("operations",.array([.string("items")]))
        #expect(service.valid(authorized,account:account))
        #expect(service.selecting(UUID().uuidString,in:authorized).items("operations").isEmpty)
        for key in ["entry","declaration","method","id","installation","origin","scopes"] {
            #expect(!service.valid(authorized,account:account.updating(key,.string("other"))))
        }
    }
}
