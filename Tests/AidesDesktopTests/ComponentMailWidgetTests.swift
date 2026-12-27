import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentMailWidgetTests {
    typealias Counter = MailWidgetCounter

    @Test func optionalCountsNeverImplyAnotherGrant() {
        let operations: Set<String> = ["refresh","snapshot","important","pending","today"]
        for counter in Counter.allCases {
            var draft = ComponentAccountDraft()
            if let key = counter.scope { draft.setMailScope(key,enabled:true) }
            #expect(draft.scopes.isEmpty)
            for grant in Counter.prerequisites { draft.setMailScope(grant,enabled:true) }
            #expect(InboxAccount.authorized(operations,scopes:draft.scopes) == ["refresh","snapshot"])
            if let key = counter.scope { draft.setMailScope(key,enabled:true) }
            let allowed: Set<String> = ["refresh","snapshot",counter.rawValue]
            #expect(InboxAccount.authorized(operations,scopes:draft.scopes) == allowed)
            #expect(Counter.validBinding(allowed))
            #expect(!Counter.validBinding(allowed.subtracting(["refresh"])))
            for profile in ComponentMailProfile.allCases {
                #expect(profile.allows(draft.scopes) == !profile.sending)
                let row = ComponentJSON.object(["entry":.string(profile.rawValue),"declaration":.string(profile.rawValue),
                    "method":.string("appPassword"),"origin":.string(profile.origin),"scopes":.array(draft.scopes.map(ComponentJSON.string))])
                if !profile.sending {
                    let options = operations.map { ComponentJSON.object(["id":.string($0)]) }
                    #expect(profile.permitted(options,account:row) == allowed)
                }
            }
            for key in Counter.prerequisites {
                var reduced = draft
                reduced.setMailScope(key,enabled:false)
                #expect(InboxAccount.authorized(operations,scopes:reduced.scopes).isEmpty)
                #expect(Set(reduced.scopes).isDisjoint(with:Counter.optionalScopes))
            }
        }
    }

    @Test func browserPermissionsUseTheExactHostProfileAndNeverManualSecrets() {
        for mail in [MailOAuthProvider.fastmail, .outlook] {
            let provider = mail.rawValue
            let choice = ComponentJSON.object(["id":.string(provider),"origin":.string(mail.origin)])
            let scopes = ["mail.list","mail.sync","mail.pending"]
            var draft = ComponentAccountDraft(name:"Studio",declaration:provider,method:"oauth",
                subject:"test",scopeText:scopes.joined(separator:","))
            func collect() -> [String:ComponentJSON]? {
                draft.fields(installation:"item",entry:provider,choices:[choice],replacing:nil,allowedOAuthScopes:scopes)
            }
            #expect(collect()?["scopes"] == .array(scopes.map(ComponentJSON.string)))
            draft.scopeText = "mail.pending, mail.list"
            #expect(collect() == nil)
            draft.scopeText = "mail.list, mail.sync, mail.today"
            #expect(collect() == nil)
            draft.scopeText = "mail.list, mail.sync"
            draft.method = "token"
            #expect(collect() == nil)
            let account = choice.updating("entry",.string(provider)).updating("declaration",.string(provider))
                .updating("method",.string("oauth"))
            #expect(mail.matches(account))
            #expect(!mail.matches(account.updating("method",.string("token"))))
            #expect(!mail.matches(account.updating("declaration",.string("gmail"))))
            #expect(MailOAuthProvider.connector(entry:provider,choices:[choice.updating("origin",.string("https://invalid.example"))]) == nil)
        }
        for other in ["gmail","gmailagent","smtp","icloudsmtp"] {
            #expect(MailOAuthProvider(rawValue:other) == nil)
        }
    }

    @Test func translatedOptionalGrantDescriptionsAreDistinct() throws {
        let name = "aides.mail.counter." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: name))
        defer { preferences.removePersistentDomain(forName: name) }
        let locale = DesktopLocalization(preferences: preferences)
        DesktopLocalization.$shared.withValue(locale) {
            let options = [Counter.important, .pending, .today]
            locale.language = .simplifiedChinese
            #expect(options.map(\.label) == ["重要邮件（已加星标或旗标）", "待回复（已加星标或旗标且未读）", "按计划时区统计今日收件"])
            locale.language = .english
            #expect(options.map(\.label) == ["Important (starred or flagged)", "Pending reply (unread and starred or flagged)",
                                             "Received today in the schedule’s time zone"])
        }
    }
}

extension ComponentMailWidgetTests {
    private func json(_ text: String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self,from:Data(text.utf8))
    }

    @Test func onlyEnabledScheduleForTheBoundAccountCanReadOneCounter() async throws {
        let area = UUID()
        let service = try json(#"""
        {"connections":[{"id":"imap","origin":"https://imap.invalid"}],"operations":[
          {"id":"refresh","connection":"imap","availability":["automation"],
           "execution":{"adapter":"host","version":1,"capability":"sync","action":"refresh","profile":{"id":"imap"}}},
          {"id":"pending","connection":"imap","availability":["widget"],
           "execution":{"adapter":"host","version":1,"capability":"service","action":"read","profile":{"id":"imap"}}},
          {"id":"snapshot","connection":"imap","availability":["widget"],
           "execution":{"adapter":"host","version":1,"capability":"service","action":"read","profile":{"id":"imap"}}}]}
        """#)
        #expect(Counter.offered(by:service,provider:"imap") == ["mail.pending"])
        #expect(Counter.offered(by:service,provider:"icloud").isEmpty)
        let entry = try json(#"{"id":"imap-pending","requires":["connector:imap"]}"#)
        let manifest = ComponentJSON.object(["widgets":.array([entry,entry.updating("id",.string("imap"))])])
        let package = ComponentJSON.object(["id":.string("install"),"manifest":manifest,"connectors":.object(["imap":service])])
        let page = try json(#"""
        {"id":"widget","kind":"widget","entry":"imap-pending","installation":"install","enabled":true,
         "version":3,"connector":"first","connectorVersion":2}
        """#).updating("area",.string(area.uuidString))
        let unread = page.updating("id",.string("unread")).updating("entry",.string("imap"))
        let binding = try json(#"""
        {"id":"first","kind":"connector","entry":"imap","installation":"install","enabled":true,
         "version":2,"connection":"a","operations":["refresh","pending","snapshot"]}
        """#).updating("area",.string(area.uuidString))
        let account = try json(#"""
        {"id":"a","installation":"install","entry":"imap","declaration":"imap","origin":"https://imap.invalid",
         "method":"appPassword","name":"Studio","scopes":["mail.list","mail.sync","mail.pending"]}
        """#)
        let rule = try json(#"{"binding":"first","operation":"refresh","trigger":"schedule","network":true,"enabled":true}"#)
        let correct = try json(#"{"target":"imap","dataSources":[{"id":"pending","operation":"pending","input":{}}]}"#)
        var current = ComponentJSON.null
        var body = correct
        var requests: [ComponentClient.Payload] = []
        let client = ComponentClient(area:area) { input in
            if input["action"] == .string("catalog") { return current }
            requests.append(input)
            return .object(["page":body])
        }
        func load(_ widget:ComponentJSON, _ link:ComponentJSON, _ principal:ComponentJSON,
                  _ schedule:ComponentJSON, enabled:Bool = true) async {
            current = .object(["revision":.number(1),"areaEnabled":.bool(enabled),"installations":.array([package]),
                "connections":.array([principal,account.updating("id",.string("b"))]),
                "bindings":.array([widget,link,unread]),"rules":.array([schedule]),"widgetRevision":.number(1)])
            await client.refresh(force:true)
        }
        let fields:ComponentClient.Payload = ["source":.string("pending"),"operation":.string("pending"),
                                         "readOnly":.bool(true),"input":.object([:])]
        for bad in [rule.updating("binding",.string("second")),rule.updating("network",.bool(false)),
                    rule.updating("enabled",.bool(false)),rule.updating("trigger",.string("manual")),
                    rule.updating("operation",.string("other"))] {
            await load(page,binding,account,bad)
            #expect(client.pages("widget").isEmpty)
            await #expect(throws:CancellationError.self) { try await client.pageRequest("invoke",binding:page,fields:fields) }
        }
        await load(page,binding,account,rule,enabled:false)
        #expect(client.pages("widget").isEmpty)
        for bad in [binding.updating("enabled",.bool(false)),binding.updating("version",.number(3)),
                    binding.updating("area",.string(UUID().uuidString)),binding.updating("installation",.string("fork")),
                    binding.updating("operations",.array([.string("pending")]))] {
            await load(page,bad,account,rule)
            #expect(client.pages("widget").isEmpty)
        }
        await load(page,binding,account.updating("scopes",.array([.string("mail.list"),.string("mail.sync")])),rule)
        #expect(client.pages("widget") == [unread])
        let hidden = page.updating("widgetLayout",.object(["hidden":.bool(true)]))
        await load(hidden,binding,account,rule)
        #expect(WidgetLayoutDraft(client)?.rows.first { $0.id == page.fieldID }?.hidden == true)
        await #expect(throws:CancellationError.self) { try await client.pageRequest("invoke",binding:page,fields:fields) }
        await load(page,binding,account,rule)
        #expect(client.pages("widget").count == 2)
        for (key,value) in [("source",ComponentJSON.string("today")),("operation",.string("inbox")),
                            ("input",.object(["other":.bool(true)])),("readOnly",.bool(false))] {
            var invalid = fields
            invalid[key] = value
            await #expect(throws:ComponentPage.Invalid.self) { try await client.pageRequest("invoke",binding:page,fields:invalid) }
        }
        #expect(requests.isEmpty)
        body = correct.updating("target",.string("icloud"))
        await #expect(throws:ComponentPage.Invalid.self) { try await client.pageRequest("page",binding:page) }
        body = correct.updating("dataSources",.array(correct.items("dataSources") + correct.items("dataSources")))
        await #expect(throws:ComponentPage.Invalid.self) { try await client.pageRequest("page",binding:page) }
        body = correct
        _ = try await client.pageRequest("page",binding:page)
        _ = try await client.pageRequest("invoke",binding:page,fields:fields)
        #expect(requests.filter { $0["action"] == .string("invoke") }.count == 1)
        #expect(requests.last?["operation"] == .string("pending") && requests.last?["binding"] == .string("widget"))
    }
}

extension ComponentMailWidgetTests {
    @Test func scheduleShowsOnlyApprovedCountsAndGrantsNoModelActions() throws {
        let link = try json(#"""
        {"id":"first","kind":"connector","entry":"fastmail","installation":"install","enabled":true,
         "version":2,"connection":"a","operations":["refresh","pending","today","important"]}
        """#)
        let account = try json(#"""
        {"id":"a","installation":"install","entry":"fastmail","declaration":"fastmail","origin":"https://api.fastmail.com",
         "method":"oauth","name":"Studio","scopes":["mail.list","mail.sync","mail.pending","mail.today"]}
        """#)
        let disclosure = BackgroundReadDisclosure.scope(link,account:account,input:.object([:]))
        #expect(disclosure.contains(Counter.pending.label))
        #expect(disclosure.contains(Counter.today.label + " (" + TimeZone.current.identifier + ")"))
        #expect(!disclosure.contains(Counter.important.label))
        let narrowed = link.updating("operations",.array([.string("refresh")]))
        #expect(!BackgroundReadDisclosure.scope(narrowed,account:account,input:.object([:])).contains(Counter.pending.label))
        let operations: Set<String> = ["find","extract","refresh","important","pending","today"]
        let scopes = account.strings("scopes")
        #expect(InboxAccount.authorized(operations,scopes:scopes) == ["refresh","pending","today"])
        #expect(!InboxAccount.authorized(operations,scopes:scopes + ["mail.agent"]).contains("find"))
        #expect(InboxAccount.authorized(operations,scopes:scopes + ["mail.agent","mail.local"]).contains("find"))
    }
}
