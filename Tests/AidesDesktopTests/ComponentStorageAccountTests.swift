import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ComponentStorageAccountTests {
    typealias Profile = ComponentStorageProfile

    private func choice(_ profile: Profile) -> ComponentJSON {
        .object(["id":.string(profile.rawValue),"origin":.string(profile.origin)])
    }

    @Test func graphIsDedicatedToOneDriveAndRequiresRegisteredScopes() throws {
        let drive = Profile.onedrive
        let subject = UUID().uuidString.lowercased() + ":Example-1"
        var draft = ComponentAccountDraft(name:"Studio",declaration:"onedrive",method:"oauth",
            subject:subject,scopeText:"drive.read, drive.download")
        func payload(_ scopes: [String], entry: String = "onedrive") -> [String:ComponentJSON]? {
            draft.fields(installation:"A",entry:entry,choices:[choice(drive)],replacing:nil,allowedOAuthScopes:scopes)
        }
        #expect(payload([]) == nil)
        #expect(payload(["drive.read"]) == nil)
        #expect(payload(drive.permissions,entry:"outlook") == nil)
        let fields = try #require(payload(drive.permissions))
        #expect(fields["subject"] == .string(subject) && fields["method"] == .string("oauth"))
        #expect(fields["secret"] == nil && fields["endpoint"] == nil)
        #expect(fields["scopes"] == .array([.string("drive.read"),.string("drive.download")]))
        for bad in ["drive.read, drive.upload","drive.write","drive.read, mail.list","drive.read, drive.read"] {
            draft.scopeText = bad
            #expect(payload(drive.permissions) == nil)
        }
        draft.scopeText = "drive.read, drive.write, drive.upload"
        #expect(payload(drive.permissions) != nil)
        for invalid in ["me","not-a-tenant:test","aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:a:b",subject + "/me"] {
            draft.subject = invalid
            #expect(payload(drive.permissions) == nil)
        }
        draft.subject = subject
        draft.method = "token"
        #expect(payload(drive.permissions) == nil)
        draft.method = "oauth"
        draft.endpoint = "https://example.org/"
        #expect(payload(drive.permissions) == nil)
    }

    @Test func davRequiresExplicitNetworkAndPreservesExactEncodedFolder() throws {
        let root = "https://dav.example.org:8443/remote.php/dav/files/demo/%E6%96%87%E6%A1%A3%20%25/"
        var draft = ComponentAccountDraft(name:"Studio",declaration:"webdav",method:"appPassword",
            subject:"alice",scopeText:"dav.list",endpoint:root)
        func payload() -> [String:ComponentJSON]? {
            draft.fields(installation:"A",entry:"webdav",choices:[choice(.webdav)],replacing:nil)
        }
        let fields = try #require(payload())
        #expect(fields["endpoint"] == .string(root) && fields["privateNetwork"] == .bool(false))
        #expect(fields["secret"] == nil && fields["origin"] == .string("https://webdav.invalid"))
        for invalid in ["", "http://example.org/", "https://webdav.invalid/", "https://me@example.org/",
                        "https://example.org:0/", "https://example.org/%2e./", "https://example.org/%252E%252E/",
                        "https://example.org//archive/", "https://example.org/a%2fb", "https://example.org/?folder",
                        "https://example.org/%E2%80%AEabc", "https://example.org/%E2%80%8B",
                        "https://example.org/#fragment", "https://127.0.0.1/", "https://169.254.169.254/",
                        "https://[::1]/", "https://192.168.1.8:8443/archive/"] {
            draft.endpoint = invalid
            #expect(payload() == nil, "Unexpected WebDAV address \(invalid)")
        }
        draft.privateNetwork = true
        #expect(payload()?["privateNetwork"] == .bool(true))
        draft.endpoint = "https://[fd00:ec2::254]/"
        #expect(payload() == nil)
        draft.endpoint = "https://[fd00::1234]/"
        #expect(payload() != nil)
        draft.subject = "bad:name"
        #expect(payload() == nil)
        draft.subject = "alice"
        draft.method = "token"
        #expect(payload() == nil)
    }

    @Test func webDAVRotationMayOnlyNarrowTheSameCredential() throws {
        let row = ComponentJSON.object(["id":.string("grant"),"entry":.string("webdav"),
            "installation":.string("A"),"declaration":.string("webdav"),"origin":.string(Profile.webdav.origin),
            "method":.string("appPassword"),"scopes":.array([.string("dav.list"),.string("dav.read")])])
        var draft = ComponentAccountDraft(method:"appPassword",scopeText:"dav.list")
        func replacement(_ account: ComponentJSON) -> [String:ComponentJSON]? {
            draft.fields(installation:"A",entry:"webdav",choices:[choice(.webdav)],replacing:account)
        }
        #expect(!row.accountDetail.contains(".invalid") && row.accountDetail.contains("WebDAV"))
        #expect(replacement(row) == ["connection":.string("grant"),"scopes":.array([.string("dav.list")])])
        #expect(replacement(row.updating("installation",.string("other"))) == nil)
        #expect(replacement(row.updating("origin",.string("https://elsewhere.example"))) == nil)
        for invalid in ["dav.read","dav.list, dav.create","dav.list, dav.list"] {
            draft.scopeText = invalid
            #expect(replacement(row) == nil)
        }
        #expect(!Profile.webdav.allows(["dav.list","dav.cloud"]))
        #expect(!Profile.webdav.allows(["dav.list","dav.replace"]))
    }

    @Test func accountPermissionsAreBilingual() throws {
        let suite = "aides.storage." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        DesktopLocalization.$shared.withValue(local) {
            for profile in Profile.allCases {
                for scope in profile.permissions {
                    local.language = .english
                    let english = profile.label(scope)
                    local.language = .simplifiedChinese
                    #expect(profile.label(scope) != english && english != scope, "\(profile.rawValue) · \(scope)")
                    #expect(profile.label(scope).unicodeScalars.contains { $0.properties.isIdeographic })
                    local.language = .english
                    #expect(profile.label(scope) == english)
                }
            }
        }
    }

    @Test func driveConsentUsesTheSameBilingualPermissionsAsStorage() throws {
        let suite = "aides.drive-consent." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        DesktopLocalization.$shared.withValue(local) {
            for language in [AppLanguage.english, .simplifiedChinese, .english] {
                local.language = language
                for purpose in GoogleDrivePurpose.allCases {
                    for scope in purpose.scopes {
                        let label = purpose.permissionLabel(scope)
                        #expect(label != scope)
                        #expect(label.unicodeScalars.contains { $0.properties.isIdeographic } == (language == .simplifiedChinese))
                        if purpose == .view { #expect(label == Profile.googledrive.label(scope)) }
                    }
                }
                #expect(GoogleDrivePurpose.view.permissionLabel("drive.export") ==
                    (language == .english ? "Export supported Google documents" : "导出支持的 Google 文档"))
                #expect(GoogleDrivePurpose.agent.permissionLabel("drive.export") == "drive.export")
                #expect(GoogleDrivePurpose.agent.permissionLabel("drive.read") != Profile.googledrive.label("drive.read"))
                #expect(Profile.onedrive.label("drive.read") != Profile.googledrive.label("drive.read"))
                #expect(Profile.webdav.label("drive.read") == "drive.read")
            }
        }
    }

    @Test func storageSummariesMatchConsentAndKeepUnknownGrants() throws {
        let suite = "aides.storage-summary." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        DesktopLocalization.$shared.withValue(local) {
            let agent = GoogleDrivePurpose.agent
            for entry in Profile.allCases.map(\.rawValue) + [agent.rawValue] {
                let profile = Profile(rawValue:entry)
                let method = profile?.method ?? "oauth"
                let origin = profile?.origin ?? agent.origin
                let scopes = (profile?.permissions ?? agent.scopes.sorted()) + ["unknown.grant"]
                let row = ComponentJSON.object(["entry":.string(entry), "method":.string(method),
                    "declaration":.string(entry), "origin":.string(origin), "scopes":.array(scopes.map(ComponentJSON.string))])
                let connection = AccountConnectionSummary(id:UUID(), installation:UUID(), component:"Example",
                    entry:entry, declaration:entry, method:method, name:"Example", scopes:scopes, owner:nil,
                    paused:false, status:.active, bindings:[])
                for language in [AppLanguage.english, .simplifiedChinese, .english] {
                    local.language = language
                    let labels = scopes.map { profile?.label($0) ?? agent.permissionLabel($0) }
                    let expected = labels.joined(separator:" · ")
                    #expect(row.accountDetail.hasSuffix(expected))
                    #expect(connection.scopeSummary(connection.scopes) == expected)
                    #expect(connection.scopeSummary([scopes[0]]) == labels[0])
                    #expect(expected.hasSuffix("unknown.grant"))
                    let raw = scopes.joined(separator:", ")
                    for key in ["entry", "declaration", "method", "origin"] {
                        #expect(row.updating(key, .string("other")).accountDetail.hasSuffix(raw))
                    }
                }
            }
        }
    }
}
