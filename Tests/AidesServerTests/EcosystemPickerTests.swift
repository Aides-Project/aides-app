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
            #expect(fields["mimetypes"] == file.mime)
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

#if DEBUG
extension EcosystemPickerTests {
    @Test func scopedTokenExchangeVerifiesBothAccountsAndFileCapabilities() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/drive_picker.py")
        let server = Process(), pipe = Pipe()
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor:anchor,port:port)
        let profiles = try GoogleOfficeFile.allCases.map(provider)
        let auth = OAuthCoordinator(providers:profiles,transport:transport)
        try await OAuthCoordinator.$current.withValue(auth) {
            func verify(_ product: GoogleOfficeFile, _ mode: String) async throws -> CJ {
                try mode.write(to:root.appending(path:"scenario"),atomically:true,encoding:.utf8)
                let source = try #require(profiles.first { $0.id == product.rawValue })
                let picker = try GoogleDrivePicker(port:49152,office:source)
                let parts = try #require(URLComponents(url:picker.authorization(),resolvingAgainstBaseURL:false))
                let items = try #require(parts.queryItems)
                let state = try #require(items.first { $0.name == "state" }?.value)
                let challenge = try #require(items.first { $0.name == "code_challenge" }?.value)
                let target = product.callback + "?state=" + state + "&code=synthetic%2B%2F%3D" + challenge +
                    "&scope=" + GoogleDrivePicker.scope + "&picked_file_ids=Pick_Me-1"
                return try await picker.verify(picker.parse(target),existing:"office",transport:transport,check:{})
            }
            for product in GoogleOfficeFile.allCases {
                let mode: String = switch product {
                case .docs, .docsAgent: "docs"
                case .sheets, .sheetsAgent: "sheets"
                case .slides, .slidesAgent: "slides"
                }
                #expect(try await verify(product,mode) == .object(["selectedID":.string("Pick_Me-1"),"editable":.bool(true)]))
            }
            #expect(try await verify(.docs,"readonly")["editable"] == .bool(false))
            #expect(try await verify(.docs,"locked")["editable"] == .bool(false))
            await #expect(throws:GoogleDrivePicker.AccountMismatch.self) { try await verify(.docs,"wrong") }
            for mode in ["wide","offline","denied","different","folder","shortcut","trashed","unauthorized",
                         "missing","drift","sheets","slides","401","403","429","500"] {
                await #expect(throws:(any Error).self) { try await verify(.docs,mode) }
            }
            let events = try String(contentsOf:root.appending(path:"calls"),encoding:.utf8).split(separator:"\n")
            #expect(Array(events.prefix(5)) == ["exchange","about-original","about-new","picked","durable"])
            #expect(!events.contains("revoke"))
        }
    }
}
#endif
