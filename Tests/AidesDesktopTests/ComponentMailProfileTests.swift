import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentMailProfileTests {
    typealias Profile = ComponentMailProfile

    @Test func presetsCannotBeRedirectedOrUsedForPrivateTargets() {
        for profile in [Profile.icloud, .icloudsmtp] {
            let expected = profile.sending ? "smtp+starttls://smtp.mail.me.com:587" : "imaps://imap.mail.me.com:993"
            #expect(profile.endpoint(.init(), privateNetwork:false) == expected)
            #expect(profile.endpoint(.init(), privateNetwork:true) == nil)
            #expect(profile.endpoint(.init(host:"mail.invalid"), privateNetwork:false) == nil)
            #expect(profile.endpoint(.init(port:"465"), privateNetwork:false) == nil)
            #expect(profile.acceptsLogin("user@icloud.com"))
            #expect(profile.acceptsLogin("user@me.com"))
            #expect(!profile.acceptsLogin("user@icloud.com.other"))
            #expect(profile.acceptsLogin("user") == !profile.sending)
        }
    }

    @Test func customHostsOnlyAllowExplicitEncryptedMailProtocols() {
        for profile in [Profile.imap, .smtp] {
            var server = Profile.Server(host:"MAIL.example", port:"993")
            let scheme = profile.sending ? "smtps" : "imaps"
            #expect(profile.endpoint(server, privateNetwork:false) == scheme + "://mail.example:993")
            server.startTLS = true
            server.port = "587"
            let expected: String? = profile.sending ? "smtp+starttls://mail.example:587" : nil
            #expect(profile.endpoint(server, privateNetwork:true) == expected)
            for port in ["", "0", "-1", "000993", "65536", "587/foo"] {
                #expect(profile.endpoint(.init(host:"mail.example",port:port),privateNetwork:false) == nil)
            }
            for host in ["", "localhost", "login@mail.example", "smtp://mail.example", "mail.example:25",
                         "mail.example/path", "mail.example?", "mail.example#x", "mail.example%40evil.com",
                         "imap.gmail.com", "smtp.mail.me.com", "mail.google.com", "mail.icloud.com", "mail..example"] {
                #expect(profile.endpoint(.init(host:host,port:"993"),privateNetwork:true) == nil)
            }
            #expect(profile.acceptsLogin("user@example.test"))
            #expect(profile.acceptsLogin("user") == !profile.sending)
            for user in ["", "user@gmail.com", "user@me.com", "user@sub.google.com",
                         "user@@example.com", "user@example", "user@example.com\nBcc:other@example.com"] {
                #expect(!profile.acceptsLogin(user))
            }
        }
    }

    @Test func separateScopesAndAccountIdentity() {
        for profile in Profile.allCases {
            #expect(profile.allows(profile.permissions))
            #expect(!profile.allows([]))
            #expect(profile.allows(["mail.send"]) == profile.sending)
            #expect(profile.allows(["mail.body"]) == !profile.sending)
            #expect(!profile.allows(["mail.send","mail.agent"]))
            let account = ComponentJSON.object(["declaration":.string(profile.rawValue), "origin":.string(profile.origin),
                "method":.string("appPassword"), "entry":.string(profile.rawValue)])
            #expect(Profile.account(account) == profile)
            #expect(Profile.account(account.updating("entry",.string("other"))) == nil)
            #expect(Profile.account(account.updating("method",.string("token"))) == nil)
            #expect(Profile.account(account.updating("origin",.string("https://other.example"))) == nil)
        }
    }
}
