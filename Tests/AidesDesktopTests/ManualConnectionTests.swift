import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ManualConnectionTests {
    @Test func malformedManualDeclarationsNeverFallBackToTypedOrigins() {
        for entry in ["webdav", "notion", "imap", "smtp", "icloud", "icloudsmtp"] {
            let draft = ComponentAccountDraft(name:"Example", origin:"https://other.example", declaration:entry,
                                              method:"appPassword", subject:"other", scopeText:"mail.list")
            #expect(draft.fields(installation:"I", entry:entry, choices:[], replacing:nil) == nil)
        }
    }

    @Test func genericMailMatchesProviderBoundariesAndExplicitNetworkChoice() {
        for profile in [ComponentMailProfile.imap, .smtp] {
            for host in ["imap.fastmail.com", "Outlook.Office365.com", "smtp-mail.outlook.com", "smtp.gmail.com",
                         "imap.mail.me.com", "127.0.0.1", "169.254.169.254", "::1", "fd00:ec2::254"] {
                for privateNetwork in [false, true] {
                    #expect(profile.endpoint(.init(host:host, port:"993"), privateNetwork:privateNetwork) == nil)
                }
            }
            for host in ["192.168.1.8", "fd00::abcd"] {
                #expect(profile.endpoint(.init(host:host, port:"993"), privateNetwork:false) == nil)
                #expect(profile.endpoint(.init(host:host, port:"993"), privateNetwork:true) != nil)
            }
            for login in ["someone@outlook.com", "demo@EXAMPLE.onmicrosoft.com", "me@fastmail.com"] {
                #expect(!profile.acceptsLogin(login))
            }
            #expect(profile.acceptsLogin("someone@outlook.com.example"))
            #expect(profile.endpoint(.init(host:"imap.fastmail.com.example", port:"993"), privateNetwork:false) != nil)
        }
        #expect(Set(MailWidgetCounter.optionalScopes) == Set(ManualConnectionPolicy.counters))
        #expect(!ComponentMailProfile.icloud.allows(["mail.list", "mail.send"]))
        #expect(!ComponentMailProfile.icloudsmtp.allows(["mail.list", "mail.send"]))
    }

    @Test func secretValidationNeverNormalizesTypedInput() {
        for profile in ["imap", "smtp", "icloud", "icloudsmtp", "notion", "webdav"] {
            for value in ["", " leading", "trailing ", "line\nbreak"] {
                #expect(!ManualConnectionPolicy.validSecret(value, declaration:profile, subject:"me"))
            }
            #expect(ManualConnectionPolicy.validSecret("synthetic", declaration:profile, subject:"me"))
        }
        #expect(!NotionConnection.validToken("two words"))
        #expect(!ManualConnectionPolicy.validSecret(String(repeating:"x", count:1025), declaration:"icloud", subject:"me"))
    }

    @Test func manualConnectionGuidanceIsLocalized() {
        for message in [
            "Manage Notion connections",
            "In Content access, share only the page or database you need. Notion also shares its child pages. Each Area still needs a separate selection.",
            "For replies and forwards, use the same full email address for IMAP and SMTP. A username alone works for receiving only.",
            "Use a revocable app password restricted to this folder. Test the connection to verify access to the root."
        ] {
            #expect(L10n.lookup(message, language:.english) == message)
            #expect(L10n.lookup(message, language:.simplifiedChinese) != message)
        }
    }
}
