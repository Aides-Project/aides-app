#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AuthorizationDisclosureTests {
    @Test func credentialErrorsAndDeviceRolesStayDistinctInBothLanguages() throws {
        let suite = "authorization-disclosure-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: prefs)
        DesktopLocalization.$shared.withValue(localization) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                localization.language = language
                let chinese = language == .simplifiedChinese
                let origin = PairedDevice(name: "Laptop"), host = PairedDevice(name: "Studio")
                let workspace = Workspace(preview: true)
                workspace.previewConnection(WorkspaceConnection(mode: .remote("https://studio.example.test")))
                workspace.state.devices = [origin, host]
                workspace.deviceID = origin.id
                workspace.files.board.host = host.id
                let disclosure = workspace.accountDevices
                #expect(disclosure.contains(origin.name) && disclosure.contains(host.name))
                let draft = ComponentMailProfile.permissionLabel("mail.draft", sending: true)
                #expect(draft.contains(chinese ? "工作区主机" : "workspace host"))
                #expect(!draft.contains(chinese ? "本机" : "this host"))
                #expect(draft != ComponentMailProfile.permissionLabel("mail.draft", sending: false))

                let failures: [ChatGPTBrowserSignIn.Failure] = [
                    .unsupported, .denied, .expired, .cancelled, .changed, .browser, .listener, .offline, .failed, .uncertain
                ]
                let messages = failures.map { L10n.error($0.rawValue) }
                #expect(Set(messages).count == failures.count)
                for (failure, message) in zip(failures, messages) {
                    #expect((message != failure.rawValue) == chinese)
                }
                let errors: [Error] = [ServerError.response(status: 404, message: "untrusted"),
                                       ServerError.response(status: 403, message: "untrusted"),
                                       ServerError.response(status: 409, message: "untrusted"),
                                       URLError(.notConnectedToInternet), ServerError.invalidResponse]
                let notices = errors.map(ResourceNotice.message)
                #expect(Set(notices).count == errors.count)
                #expect(!notices.joined().contains("untrusted"))
                let statuses: [ComponentAccountReview.Status] = [.connected, .expired, .unavailable]
                let summary = statuses.map(\.message) + ComponentAccountReview.Result.allCases.map(\.message)
                #expect(Set(summary).count == summary.count)
                if chinese {
                    for line in notices + summary {
                        #expect(line.contains { $0.unicodeScalars.first?.properties.isIdeographic == true })
                    }
                }
            }
        }
    }
}
#endif
