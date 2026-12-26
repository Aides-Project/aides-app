import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct ChatCardViewTests {
    @Test func labelsUseOnlySelectedDeclaredColumnsAndOptions() throws {
        let page = try JSONDecoder().decode(ComponentJSON.self, from: Data(#"""
            {"title":"@l10n:title","emptyState":"@l10n:empty","state":{"draft":"not for cards"},
             "dataSources":[{"id":"other","operation":"unrelated"},{"id":"rows","operation":"list"}],
             "layout":[{"type":"text","text":"@l10n:origin.credit"},
                       {"type":"text","text":"@l10n:hidden.credit","visibleWhen":{"field":"x"}},
                       {"source":"other","columns":{"status":{"label":"@l10n:other"}}},
                       {"children":[{"source":"rows","columns":{"status":{"label":"@l10n:state"},
                         "secret":{"label":"@l10n:private"}},"children":[{"initialField":"status",
                          "options":["open"],"optionLabels":["@l10n:open"]}]}]}]}
            """#.utf8))
        let labels = ServerState.chatLabels(page, definitions: ["locales/en.json":.object([
            "state":.string("Status"), "open":.string("Open"), "other":.string("Other"),
            "origin.credit":.string("Dataset A"), "hidden.credit":.string("Secret"),
            "private":.string("Hidden"), "empty":.string("No results"), "title":.string("List")
        ])], operation:"list", fields:["items.status"])
        #expect(labels["columns"]?["items.status"]?["label"] == .string("@l10n:state"))
        #expect(labels["columns"]?["secret"] == nil)
        #expect(labels["choices"]?["items.status"]?["open"] == .string("@l10n:open"))
        #expect(labels["state"] == nil)
        #expect(labels["credits"] == .array([.string("@l10n:origin.credit")]))
        #expect(labels["locales"]?["en"] == .object([
            "state":.string("Status"), "open":.string("Open"),
            "empty":.string("No results"), "title":.string("List"), "origin.credit":.string("Dataset A")
        ]))
    }
}

extension ChatCardViewTests {
    private func object(_ raw: String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self,from:Data(raw.utf8))
    }

    @Test func agentOnlyAndOtherNonPageReadsUseBoundConnectorAndSelectedFields() throws {
        let en = try object(#"""
          {"connector.gmailagent.name":"Gmail · Chat","connector.gmail.name":"Gmail · Mailbox",
           "field.subject":"Subject","field.sender":"Sender","field.date":"Received",
           "field.bad":"{count} records","field.account":"Account","ui.subject.secret":"Not a subject"}
          """#)
        let zh = try object(#"""
          {"connector.gmailagent.name":"Gmail · 对话","connector.gmail.name":"Gmail · 收件箱",
           "field.subject":"主题","field.sender":"发件人","field.date":"收信时间","field.account":"账户"}
          """#)
        let labels = ServerState.chatLabels(.null, definitions:["locales/en.json":en,"locales/zh-Hans.json":zh],
            operation:"find",fields:["items.subject","items.sender","items.date","items.bad"],
            connector:"gmailagent",name:"Gmail · Chat")
        #expect(labels["title"] == .string("@l10n:connector.gmailagent.name"))
        #expect(labels["locales"]?["zh-Hans"]?["connector.gmailagent.name"] == .string("Gmail · 对话"))
        #expect(labels["locales"]?["en"]?["connector.gmail.name"] == nil)
        #expect(labels["locales"]?["zh-Hans"]?["field.account"] == nil)
        #expect(labels["columns"]?["items.bad"] == nil)
        #expect(labels["choices"]?["items.subject"] == nil)
        for field in ["subject","sender","date"] {
            #expect(labels["columns"]?["items." + field]?["label"] == .string("@l10n:field." + field))
            #expect(labels["locales"]?["en"]?["field." + field] == en["field." + field])
            #expect(labels["locales"]?["zh-Hans"]?["field." + field] == zh["field." + field])
        }
    }

    @Test func translatedEnumChoicesAreSchemaBoundAndNeverUseProviderText() throws {
        let schema = try object(#"""
          {"type":"object","properties":{"status":{"type":"string","enum":["ok","empty"]},
           "items":{"type":"array","items":{"type":"object","properties":{
             "type":{"type":"string","enum":["file","folder"]},"title":{"type":"string"}}}}}}
          """#)
        let en = try object(#"""
          {"field.type":"Type","ui.type.file":"File","ui.type.folder":"Folder","ui.type.secret":"Other",
           "ui.title.file":"Not a file","ui.status.ok":"OK","ui.status.empty":"No matches"}
          """#)
        let labels = ServerState.chatLabels(.null, definitions:["locales/en.json":en],operation:"find",
            fields:["items.type","items.title","status"],connector:"driveagent",name:"Drive",output:schema)
        #expect(labels["title"] == .string("Drive"))
        #expect(labels["choices"]?["items.type"]?["file"] == .string("@l10n:ui.type.file"))
        #expect(labels["choices"]?["status"]?["empty"] == .string("@l10n:ui.status.empty"))
        #expect(labels["choices"]?["items.title"] == nil)
        #expect(labels["locales"]?["en"]?["ui.type.secret"] == nil)
        #expect(labels["arrays"] == .object(["items.type":.string("items"),"items.title":.string("items")]))
    }

    @Test func terminalResultActionSelectsTheMatchingExitCodeLabel() throws {
        let page = try object(#"""
          {"actions":[{"id":"show","operation":"location"},{"id":"list","operation":"entries"}],
           "layout":[{"type":"result","action":"show","columns":{"exitCode":{"label":"@l10n:other"}}},
                     {"type":"result","action":"list","columns":{"exitCode":{"label":"@l10n:inspect.exitCode"},
                      "output":{"label":"@l10n:content"}}}]}
          """#)
        let labels = ServerState.chatLabels(page, definitions:[
            "locales/en.json":.object(["inspect.exitCode":.string("Exit code"),"other":.string("Other")]),
            "locales/zh-Hans.json":.object(["inspect.exitCode":.string("退出码")])
        ],operation:"entries",fields:["exitCode"])
        #expect(labels["columns"]?["exitCode"]?["label"] == .string("@l10n:inspect.exitCode"))
        #expect(labels["columns"]?["output"] == nil)
        #expect(labels["locales"]?["en"]?["other"] == nil)
        #expect(labels["locales"]?["en"]?["inspect.exitCode"] == .string("Exit code"))
        #expect(labels["locales"]?["zh-Hans"]?["inspect.exitCode"] == .string("退出码"))
    }

    @Test func weeklyFieldsAreClassifiedBySchemaNotLeafName() throws {
        let output = try object(#"""
          {"type":"object","properties":{"net":{"type":"string"},"through":{"type":"string"},
           "days":{"type":"array","items":{"type":"object","properties":{"through":{"type":"string"},"net":{"type":"string"}}}},
           "items":{"type":"array","items":{"type":"object","properties":{"category":{"type":"string"},"amount":{"type":"string"}}}}}}
          """#)
        let page = try object(#"""
          {"dataSources":[{"id":"week","operation":"weekly"}],"layout":[
            {"type":"stat","source":"week","columns":{"net":{"label":"Change","format":"decimal","scale":2}}},
            {"type":"chart","source":"week","columns":{"amount":{"label":"Category total","format":"decimal"}}}]}
          """#)
        let labels = ServerState.chatLabels(page,definitions:[:],operation:"weekly",
            fields:["through","net","days.through","days.net","items.category","items.amount"],output:output)
        #expect(labels["arrays"] == .object(["days.through":.string("days"),"days.net":.string("days"),
                                             "items.category":.string("items"),"items.amount":.string("items")]))
        #expect(labels["columns"]?["days.net"]?["format"] == .string("decimal"))
        #expect(labels["columns"]?["items.amount"]?["label"] == .string("Category total"))
    }
}

extension ChatCardViewTests {
    @Test func operationLabelsAreStaticAndIndependentOfBinding() throws {
        let en = try object(#"""
          {"component.name":"Files","op.recent":"Recently modified items","op.read":"Read {title}"}
          """#)
        let zh = try object(#"""
          {"component.name":"文件","op.recent":"最近修改","op.read":"读取 {title}","op.other":"其他"}
          """#)
        let definitions = ["locales/en.json":en,"locales/zh-Hans.json":zh]
        let result = ServerState.chatLabels(.null,definitions:definitions,operation:"recent",fields:[])
        #expect(result["operation"] == .string("@l10n:op.recent"))
        #expect(result["component"] == .string("@l10n:component.name"))
        #expect(result["locales"]?["zh-Hans"]?["op.recent"] == .string("最近修改"))
        #expect(result["locales"]?["en"]?["op.recent"] == .string("Recently modified items"))
        #expect(result["locales"]?["zh-Hans"]?["op.read"] == nil)
        #expect(result["source"] == nil)
        for id in ["read","other"] {
            let unverified = ServerState.chatLabels(.null,definitions:definitions,operation:id,fields:[])
            #expect(unverified["operation"] == nil)
        }
    }

    @Test func dateFallbackNeedsSameConnectorOperationPathAndConsistentFormat() throws {
        let manifest = try JSONDecoder().decode(ComponentManifest.self,from:Data(#"""
          {"schemaVersion":1,"id":"drive","version":"1.0.0","name":"Drive","widgets":[
           {"id":"recent","name":"Recent","entry":"widgets/recent.json","requires":["connector:drive"]},
           {"id":"peer","name":"Peer","entry":"widgets/peer.json","requires":["connector:drive"]},
           {"id":"other","name":"Other","entry":"widgets/other.json","requires":["connector:other"]}]}
          """#.utf8))
        let widget = try object(#"""
          {"dataSources":[{"id":"rows","operation":"recent","input":{"secret":"private"}}],
           "layout":[{"type":"list","source":"rows","columns":{
             "modified":{"label":"@l10n:hidden","format":"dateTime","timeZone":"local","detail":true},
             "day":{"format":"date"},"count":{"format":"dateTime","timeZone":"UTC"}}}]}
          """#)
        let other = try object(#"""
          {"dataSources":[{"id":"rows","operation":"recent"}],
           "layout":[{"type":"list","source":"rows","columns":{
             "modified":{"label":"Do not borrow","format":"dateTime","timeZone":"UTC"}}}]}
          """#)
        let output = try object(#"""
          {"type":"object","properties":{"modified":{"type":"string"},"items":{"type":"array",
           "items":{"type":"object","properties":{"modified":{"type":"string"},"day":{"type":"string"},
           "count":{"type":"integer"}}}}}}
          """#)
        var definitions: [String:ComponentJSON] = ["widgets/recent.json":widget, "widgets/other.json":other,
            "locales/en.json":.object(["hidden":.string("Private"),"field.modified":.string("Last modified")])]
        func labels(_ operation: String = "recent", page: ComponentJSON = .null) -> ComponentJSON {
            ServerState.chatLabels(page,definitions:definitions,operation:operation,
                 fields:["modified","items.modified","items.day","items.count"],connector:"drive",
                 output:output,manifest:manifest)
        }
        let result = labels()
        #expect(result["columns"]?["items.modified"] == .object(["format":.string("dateTime"),
              "timeZone":.string("local"),"label":.string("@l10n:field.modified")]))
        #expect(result["columns"]?["items.day"] == .object(["format":.string("date")]))
        #expect(result["columns"]?["items.count"] == nil)
        #expect(result["columns"]?["modified"]?["format"] == nil)
        #expect(result["locales"]?["en"]?["hidden"] == nil)
        #expect(result["dataSources"] == nil)
        #expect(labels("browse")["columns"]?["items.modified"]?["format"] == nil)
        definitions["widgets/peer.json"] = other
        #expect(labels()["columns"]?["items.modified"]?["format"] == nil)
        #expect(labels(page:other)["columns"]?["items.modified"]?["timeZone"] == .string("UTC"))
    }
}

extension ChatCardViewTests {
    @Test func chatOnlyDateFormatRequiresSameDeclaredFieldLabelAndSchema() throws {
        let manifest = try JSONDecoder().decode(ComponentManifest.self,from:Data(#"""
          {"schemaVersion":1,"id":"mail","version":"1.0.0","name":"Mail","connectors":[
            {"id":"manual","name":"Inbox","entry":"connector/manual.json"},
            {"id":"agent","name":"Find","entry":"connector/agent.json"}],
           "views":[{"id":"inbox","name":"Mail","entry":"views/mail.json","requires":["connector:manual"]}]}
          """#.utf8))
        let source = try object(#"""
          {"operations":[{"id":"inbox","output":{"type":"object","properties":{
           "items":{"type":"array","items":{"type":"object","properties":{
           "date":{"type":"string","maxLength":64},"sent":{"type":"string"}}}}}}}]}
          """#)
        let page = try object(#"""
          {"dataSources":[{"id":"rows","operation":"inbox","input":{"secret":"private"}}],
           "chat":[{"connector":"agent","operation":"find","fields":["items.date","items.sent"]}],
           "emptyState":"Inbox empty","layout":[{"type":"list","source":"rows","columns":{
             "date":{"label":"@l10n:field.date","format":"dateTime","timeZone":"local","detail":true},
             "sent":{"label":"@l10n:other","format":"dateTime","timeZone":"UTC"}}}]}
          """#)
        let output = try #require(source["operations"]?.arrayValue?.first?["output"])
        let definitions: [String:ComponentJSON] = ["views/mail.json":page,"connector/manual.json":source,
            "locales/en.json":.object(["other":.string("Other"),"field.sent":.string("Sent"),
                                       "field.date":.string("Received")])]
        func labels(_ schema: ComponentJSON, operation: String = "find") -> ComponentJSON {
            ServerState.chatLabels(.null,definitions:definitions,operation:operation,
                 fields:["items.date","items.sent"],connector:"agent",
                 output:schema,manifest:manifest,declaration:"views/mail.json")
        }
        let result = labels(output)
        #expect(result["columns"]?["items.date"] == .object(["format":.string("dateTime"),
              "timeZone":.string("local"),"label":.string("@l10n:field.date")]))
        #expect(result["columns"]?["items.sent"]?["format"] == nil)
        #expect(result["empty"] == nil && result["dataSources"] == nil)
        #expect(result["locales"]?["en"]?["other"] == nil)
        #expect(labels(output,operation:"read")["columns"]?["items.date"]?["format"] == nil)
        let mismatch = try object(#"""
          {"type":"object","properties":{"items":{"type":"array","items":{"type":"object","properties":{
           "date":{"type":"string","maxLength":256}}}}}}
          """#)
        #expect(labels(mismatch)["columns"]?["items.date"]?["format"] == nil)
    }
}
