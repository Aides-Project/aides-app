import AidesCore
import Foundation
import XCTest
@testable import AidesDesktop

final class MicrosoftAccountNoticeTests: XCTestCase {
    private func account(_ entry: String) -> ComponentJSON {
        .object(["id":.string("synthetic"),"name":.string("Work"),
                 "entry":.string(entry),"declaration":.string(entry),
                 "origin":.string("https://graph.microsoft.com"),"method":.string("oauth")])
    }

    func testBothServicesUseOnlyMicrosoftDestinationsAfterLocalDisconnect() throws {
        let result = ComponentJSON.object(["local":.string("disconnected"),"provider":.string("unsupported"),
                                           "url":.string("https://other.example")])
        for name in ["onedrive","outlook"] {
            let row = account(name)
            let grant = try XCTUnwrap(MicrosoftGrant(row))
            let receipt = try XCTUnwrap(MailDisconnectReceipt(account:row,result:result))
            XCTAssertTrue(row.disconnectSummary.contains(MicrosoftGrant.notice))
            XCTAssertTrue(receipt.label.contains(grant.title))
            XCTAssertEqual(receipt.status,.unsupported)
            XCTAssertEqual(receipt.links.map { $0.url.absoluteString },
                           ["https://account.microsoft.com/privacy/app-access","https://myapps.microsoft.com/"])
            XCTAssertNil(MailDisconnectReceipt(account:row,result:result.updating("local",nil)))
            for key in ["origin","declaration","entry","method"] {
                let wrong = row.updating(key,.string("other"))
                XCTAssertNil(MicrosoftGrant(wrong))
                XCTAssertFalse(wrong.disconnectSummary.contains(MicrosoftGrant.notice))
                XCTAssertNil(MailDisconnectReceipt(account:wrong,result:result))
            }
        }
    }

    func testAccountDetailsAndRemovalRequireMatchingServiceAndMethod() {
        func match(_ entry:String, _ declaration:String, _ method:String) -> MicrosoftGrant? {
            MicrosoftGrant(AccountConnectionSummary(id:UUID(),installation:UUID(),component:"Example",
                entry:entry,declaration:declaration,method:method,name:"Work",scopes:[],owner:nil,
                paused:false,status:.disconnected,bindings:[]))
        }
        XCTAssertEqual(match("outlook","outlook","oauth"),.outlook)
        XCTAssertEqual(match("onedrive","onedrive","oauth"),.onedrive)
        XCTAssertNil(match("onedrive","outlook","oauth"))
        XCTAssertNil(match("onedrive","onedrive","token"))
        XCTAssertNil(match("gmail","gmail","oauth"))
    }

    func testOrganizationRefusalsAndDisconnectGuidanceAreLocalized() throws {
        let suite = "aides.microsoft." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let locale = DesktopLocalization(preferences:prefs)
        DesktopLocalization.$shared.withValue(locale) {
            for language in [AppLanguage.english,.simplifiedChinese,.english] {
                locale.language = language
                let messages = [MicrosoftGrant.notice, ExternalServiceState.adminConsentRequired.message,
                                ExternalServiceState.organizationPolicy.message] + MicrosoftGrant.destinations.map { $0.0 }
                for message in messages {
                    XCTAssertEqual(message.unicodeScalars.contains { $0.properties.isIdeographic },
                                   language == .simplifiedChinese)
                }
                XCTAssertNotEqual(messages[1],messages[2])
                XCTAssertTrue(messages[0].contains("OneDrive") && messages[0].contains("Outlook"))
            }
        }
    }
}
