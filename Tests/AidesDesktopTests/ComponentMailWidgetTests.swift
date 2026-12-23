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

    @Test func translatedOptionalGrantDescriptionsAreDistinct() {
        let strings = ["Important · starred or flagged", "Pending reply · starred or flagged and unread",
                       "Received today · schedule time zone"]
        let translated = strings.map { L10n.lookup($0,language:.simplifiedChinese) }
        #expect(translated == ["重要邮件 · 已加星标或旗标","待回复 · 已加星标或旗标且未读","今日收件 · 按计划时区"])
    }
}
