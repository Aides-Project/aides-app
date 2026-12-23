#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct DecisionDeviceRoleTests {
    @Test(arguments: [AppLanguage.english, .simplifiedChinese])
    func independentHostAndMatchingNames(_ language: AppLanguage) throws {
        let suite = "test.device.roles." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: prefs)
        localization.language = language
        DesktopLocalization.$shared.withValue(localization) {
            let zh = language == .simplifiedChinese
            let workspace = Workspace(preview: true)
            let a = PairedDevice(name: "Laptop"), b = PairedDevice(name: "Studio")
            let c = PairedDevice(name: "Reviewer"), d = PairedDevice(name: "Desktop")
            workspace.state.devices = [a, b, c, d]
            workspace.deviceID = c.id
            workspace.previewConnection(.init(mode: .remote("https://fixture.example.test")))
            workspace.files.board.profiles = [.init(d.id, alias: "Studio", enabled: false)]
            workspace.files.board.host = d.id
            var details = OperationDetails(entries: [])
            details.originDevice = a.id
            details.executionDevice = b.id
            details.approver = c.id
            let lines = details.devices.labels(in: workspace)
            let origin = zh ? "发起设备 · Laptop" : "Initiator · Laptop"
            let target = (zh ? "执行设备 · " : "Executor · ") + workspace.deviceLabel(b.id)
            let hostName = workspace.deviceLabel(d.id).replacingOccurrences(of: zh ? " · 工作区主机" : " · Workspace host", with: "")
            let host = (zh ? "工作区主机 · " : "Workspace host · ") + hostName + (zh ? " · 已配对工作区" : " · Paired workspace")
            #expect(hostName.hasPrefix("Studio · ") && hostName.contains(d.id.uuidString.prefix(6)))
            #expect(hostName != workspace.deviceLabel(b.id))
            let decision = zh ? "处理设备 · Reviewer · 这台 Mac" : "Decision by · Reviewer · This Mac"
            #expect(lines == [origin, host, target, decision])
            #expect(target.contains(b.id.uuidString.prefix(6)))
            #expect(!lines.joined().contains(workspace.address))
            for device in workspace.state.devices { #expect(!lines.joined().contains(device.id.uuidString)) }

            let pending = DecisionDevices(.object(["originDevice": .string(a.id.uuidString),
                                                   "executionDevice": .string(b.id.uuidString)]))
            let reviewing = zh ? "正在此设备上审批 · Reviewer · 这台 Mac" : "Reviewing on · Reviewer · This Mac"
            #expect(pending.labels(in: workspace, reviewing: true) == [origin, host, target, reviewing])
            workspace.state.devices.reverse()
            #expect(details.devices.labels(in: workspace) == lines)
        }
    }

    @Test(arguments: [AppLanguage.english, .simplifiedChinese])
    func largeDeviceLabelsWrapInNarrowReviewAndChat(_ language: AppLanguage) throws {
        let suite = "test.device.layout." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: prefs)
        localization.language = language
        DesktopLocalization.$shared.withValue(localization) {
            let workspace = Workspace(preview: true)
            let a = PairedDevice(name: "Laptop"), b = PairedDevice(name: "Studio")
            let c = PairedDevice(name: "Reviewer"), d = PairedDevice(name: "Studio")
            workspace.state.devices = [a, b, c, d]
            workspace.deviceID = c.id
            workspace.files.board.host = d.id
            workspace.previewConnection(.init(mode: .remote("https://fixture.example.test")))
            let labels = DecisionDevices(origin: a.id, executor: b.id).labels(in: workspace, reviewing: true)
            let chat = Chat(title: "Example", role: .task)
            workspace.files.targets[chat.id] = b.id
            @MainActor func size(_ content: some View, width: CGFloat) -> CGSize {
                let root = content.frame(width: width).lineLimit(1)
                    .environment(\.desktopTypography, DesktopTypography(ui: 20))
                return NSHostingView(rootView: root).fittingSize
            }
            let review = DecisionLabels(lines: labels)
            let narrow = size(review, width: 300)
            let wide = size(review, width: 720)
            #expect(narrow.width == 300 && narrow.height > wide.height)
            let picker = TargetPicker(workspace: workspace, chat: chat) { Issue.record("Unexpected selection") }
            let compact = size(picker, width: 210)
            let expanded = size(picker, width: 720)
            #expect(compact.width == 210 && compact.height > expanded.height)
            #expect(workspace.files.targets[chat.id] == b.id)
        }
    }

    @Test func missingRolesNeverRetargetAndLocalModeIsIndependentOfTheViewer() throws {
        let suite = "test.device.roles." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: prefs)
        localization.language = .english
        DesktopLocalization.$shared.withValue(localization) {
            let workspace = Workspace(preview: true)
            let viewer = PairedDevice(name: "Desk"), remote = PairedDevice(name: "Remote")
            workspace.state.devices = [viewer, remote]
            workspace.deviceID = viewer.id
            workspace.files.board.host = nil
            #expect(DecisionDevices(.object([:])).labels(in: workspace).isEmpty)
            let partial = DecisionDevices(origin: remote.id, executor: nil)
            #expect(partial.labels(in: workspace) == ["Initiator · Remote", "Workspace host · Unknown · Local workspace",
                                                       "Executor · Unknown"])
            workspace.files.board.host = viewer.id
            let request = DecisionDevices(origin: viewer.id, executor: remote.id, approver: viewer.id)
            #expect(request.labels(in: workspace) == [
                "Initiator · Desk · This Mac", "Workspace host · Desk · This Mac · Local workspace",
                "Executor · Remote", "Decision by · Desk · This Mac"
            ])
            workspace.previewConnection(.init(mode: .remote("https://fixture.example.test")))
            workspace.files.board.host = UUID()
            #expect(request.labels(in: workspace)[1] == "Workspace host · Unknown · Paired workspace")
            #expect(partial.labels(in: workspace).last == "Executor · Unknown")
            workspace.files.board.host = nil
            #expect(DecisionDevices.localReview(in: workspace).contains("Executor · Unknown"))
        }
    }
}
#endif
