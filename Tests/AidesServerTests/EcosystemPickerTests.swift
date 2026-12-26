#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcosystemPickerTests {
    private func provider(_ file: GoogleOfficeFile) throws -> OAuthProvider {
        let product: EcosystemGoogleOAuth.Product = switch file {
        case .docs, .docsAgent: .docs
        case .sheets, .sheetsAgent: .sheets
        case .slides, .slidesAgent: .slides
        }
        var checks: Set<TrustedOAuth.Check> = [
            .publicClient,.loopbackPKCE,.identity,.refresh,.revocation,.distribution,.limitedUse,
            .regionalAccess,.apiPermissions,.scopeMapping,.verifiedDeletion,.adminAccess,.standardTier,
            .driveAPI,.picker
        ]
        if file.agent { checks.formUnion([.agentClient,.mcpAPI]) }
        else { checks.insert(.humanOnly) }
        let project = 72000 + (try #require(GoogleOfficeFile.allCases.firstIndex(of:file)))
        let row = EcosystemGoogleOAuth.Registration(product:product,agent:file.agent,environment:.testing,
            repositoryID:987,clientID:"\(project)-fixture.apps.googleusercontent.com",reference:9,
            checks:checks,scopes:["openid","https://www.googleapis.com/auth/drive.file"])
        return try #require(EcosystemGoogleOAuth.profiles([row],environment:.testing).first)
    }

    @Test func onlyReviewedFileProjectsMayOpenTheirOwnPicker() throws {
        var clients = Set<String>()
        for file in GoogleOfficeFile.allCases {
            let source = try provider(file)
            let picker = try GoogleDrivePicker(port:49152,office:source)
            let parts = try #require(URLComponents(url:picker.authorization(),resolvingAgainstBaseURL:false))
            let items = try #require(parts.queryItems)
            let fields = Dictionary(uniqueKeysWithValues:items.map { ($0.name,$0.value ?? "") })
            let client = try #require(fields["client_id"])
            clients.insert(client)
            #expect(client == source.registeredClientID)
            #expect(fields["redirect_uri"] == "http://127.0.0.1:49152" + file.callback)
            #expect(fields["scope"] == "https://www.googleapis.com/auth/drive.file")
            #expect(fields["trigger_onepick"] == "true" && fields["access_type"] == "online")
            #expect(fields["allow_multiple"] == "false" && fields["allow_folder_selection"] == "false")
            #expect(fields["include_granted_scopes"] == "false" && fields["code_challenge_method"] == "S256")
            let state = try #require(fields["state"])
            let query = "?state=" + state + "&code=ok&scope=" + GoogleDrivePicker.scope + "&picked_file_ids=Pick_1"
            #expect(try picker.parse(file.callback + query) == .selected(code:"ok",id:"Pick_1"))
            for path in GoogleOfficeFile.allCases.map(\.callback) + [source.callbackPath,GoogleDrivePicker.path] where path != file.callback {
                #expect(throws:ComponentAdapterError.denied) { try picker.parse(path + query) }
            }
        }
        #expect(clients.count == 6)
        let drive = try GoogleDriveOAuth.profile(GoogleDrivePickerTests.review)
        #expect(throws:(any Error).self) { try GoogleDrivePicker(port:49152,office:drive) }
        #expect(GoogleOfficeFile(rawValue:"googledriveagent") == nil)
    }
}
#endif
