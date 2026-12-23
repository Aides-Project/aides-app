import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct NativeFieldLabelTests {
    private let tables: [String:ComponentJSON] = [
        "en":.object(["ui.status.verified":.string("Verified"),"ui.state.synced":.string("Synced"),
                      "ui.status.playing":.string("Playing"),"ui.state.private":.string("Never use this"),
                      "ui.kind.number":.string("Number"),"ui.bool.true":.string("Yes"),"ui.bool.false":.string("No")]),
        "zh-Hans":.object(["ui.status.verified":.string("已核验"),"ui.state.synced":.string("已同步"),
                          "ui.status.playing":.string("放映中"),"ui.kind.number":.string("数字"),
                          "ui.bool.true":.string("是"),"ui.bool.false":.string("否")]),
        "fr":.object(["ui.status.verified":.string("Vérifié"),"ui.bool.true":.string("Oui")])
    ]

    private func makePage(_ operation: String, language: String, items: String? = nil) throws -> ComponentPage {
        let entry = ComponentJSON.object(["id":.string("save"),"operation":.string(operation)])
        let node = ComponentJSON.object(["action":.string("save"),"type":.string("result"),
                                         "fields":.array(["state","status","name","kind","value"].map(ComponentJSON.string))])
            .updating("itemsKey",items.map(ComponentJSON.string))
        return try ComponentPage(.object(["title":.string("Demo"),"presentationVersion":.number(4),
                                          "actions":.array([entry]),"layout":.array([node])]),
                                 tables:tables, preferences:[language])
    }

    private func source(_ profile: String, _ operation: String) -> ComponentJSON {
        .object(["enabled":.bool(true),"version":.number(3),"resources":.array([.string("apple")]),
                 "operations":.array([.string(operation)]),"apple":.object(["profile":.string(profile),
                   "actions":.array([.string(operation)]),"revision":.number(3)])])
    }

    private func column(_ key: String, _ page: ComponentPage, _ source: ComponentJSON? = nil) -> PageColumn {
        let node = page.controls[0]
        let labels = page.resultLabels(for:node,actionID:"save",connector:source)
        return PageColumn(key,in:node,page:page,resultLabels:labels)
    }

    @Test func languagesFallbackAndUnchangedReceipt() throws {
        let pages = source("apple.pages","create")
        let raw = ComponentJSON.object(["state":.string("synced"),"status":.string("verified"),"name":.string("verified")])
        for (language,status,state,yes,no) in [("en","Verified","Synced","Yes","No"),
                                               ("zh-CN","已核验","已同步","是","否"),
                                               ("fr-CA","Vérifié","Synced","Oui","No"),
                                               ("de","Verified","Synced","Yes","No")] {
            let page = try makePage("create",language:language)
            #expect(column("status",page,pages).display(raw["status"]) == status)
            #expect(column("state",page,pages).display(raw["state"]) == state)
            #expect(column("name",page,pages).display(raw["name"]) == "verified")
            let boolean = column("value",page)
            #expect(boolean.display(.bool(true)) == yes)
            #expect(boolean.display(.bool(false)) == no)
            #expect(boolean.display(.string("true")) == "true")
            #expect(boolean.display(.string("false")) == "false")
            #expect(boolean.display(.null) == "—")
            let submit = ComponentJSON.object(["input":.object(["status":.string("$result.status")])])
            let input = try ComponentPage.parameters(submit,state:.null,row:.null,result:raw)
            #expect(input["status"] == .string("verified"))
        }
    }

    @Test func onlyAuthorizedDisplayEnumsAndExactRows() throws {
        let page = try makePage("create",language:"zh-Hans")
        let pages = source("apple.pages","create")
        for other in [nil,pages.updating("enabled",.bool(false)),pages.updating("version",.number(4)),
                      pages.updating("operations",.array([])),pages.updating("resources",.array([])),
                      pages.updating("apple",nil),source("apple.reminders","create")] {
            #expect(column("status",page,other).display(.string("verified")) == "verified")
        }
        #expect(page.resultLabels(for:page.controls[0],actionID:"other",connector:pages).isEmpty)
        #expect(column("state",page,pages).display(.string("private")) == "private")
        #expect(column("status",page,pages).display(.string("@l10n:ui.status.verified")) == "@l10n:ui.status.verified")
        #expect(column("status",page,pages).display(.string("playing")) == "playing")
        let keynote = try makePage("next",language:"zh-Hans")
        #expect(column("status",keynote,source("apple.keynote","next")).display(.string("playing")) == "放映中")
        let numbers = source("apple.numbers","inspect")
        let cells = try makePage("inspect",language:"zh-Hans",items:"cells")
        #expect(column("kind",cells,numbers).display(.string("number")) == "数字")
        #expect(column("value",cells,numbers).display(.string("number")) == "number")
        let catalog = try makePage("inspect",language:"zh-Hans",items:"catalog")
        #expect(column("kind",catalog,numbers).display(.string("number")) == "number")
    }

    @Test func legacyAndMissingLabels() throws {
        let modern = try makePage("create",language:"zh-Hans")
        let blank = try ComponentPage(modern.content,tables:["en":.object([:])],preferences:["zh-Hans"])
        #expect(column("value",blank).display(.bool(true)) == "Yes")
        #expect(column("status",blank,source("apple.pages","create")).display(.string("verified")) == "verified")
        let old = try ComponentPage(modern.content.updating("presentationVersion",.number(2)))
        #expect(column("value",old).display(.bool(false)) == L10n.text("No"))
        #expect(column("status",old,source("apple.pages","create")).display(.string("verified")) == "verified")
    }
}
