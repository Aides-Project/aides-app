import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct RuleDeviceTests {
    @Test func rolesAndSystemPermissionInstructionsAreLocalized() {
        let a = UUID(), b = UUID(), c = UUID()
        let labels = [a:"Studio", b:"Laptop", c:"Other"]
        let rule = ComponentJSON.object(["trigger":.string("record"),"enabled":.bool(true),
            "creator":.string(b.uuidString),"approvedBy":.string(c.uuidString),"executor":.string(a.uuidString),
            "target":.string(c.uuidString),"permission":.string("denied"),"preview":.bool(true)])
        let en = RuleDisclosure.devices(rule,language:.english) { labels[$0] ?? "" }
        let zh = RuleDisclosure.devices(rule,language:.simplifiedChinese) { labels[$0] ?? "" }
        #expect(en.contains("Initiator · Laptop") && en.contains("Approved by · Other"))
        #expect(en.contains("Run on · Studio") && en.contains("Notify on · Other"))
        #expect(zh.contains("运行设备 · Studio") && zh.contains("通知接收设备 · Other"))
        #expect(zh.contains("通知中显示记录标题"))
        #expect(zh.last?.contains("接收通知的 Mac") == true && zh.last?.contains("系统设置") == true)
        #expect(en.last?.contains("System Settings") == true)
    }

    @Test func receiverReportsOnlyLocalPermissionAndConfirmsBeforeDisplay() async throws {
        let workspace = UUID()
        var requests = [ComponentClient.Payload]()
        let client = ComponentClient(area:nil) { payload in
            requests.append(payload)
            return .object(["permissionChanged":.bool(payload["permission"] == .string("denied")),
                            "confirmed":.bool(payload["confirm"] == .string("live"))])
        }
        let session = RecordNotificationSession(workspace:workspace,client:client,remote:true)
        _ = try await session.poll("denied")
        #expect(requests.map { $0["action"] } == [.string("notices"), .string("noticePermission")])
        #expect(requests.allSatisfy { $0["permission"] == .string("denied") && $0["workspace"] == .string(workspace.uuidString) })
        #expect(try await session.canDeliver("live"))
        #expect(try await !session.canDeliver("revoked"))
        #expect(requests.allSatisfy { $0["device"] == nil && $0["target"] == nil && $0["title"] == nil })
    }

    @Test func olderServerGetsOneOrdinaryPollWithoutNewActions() async throws {
        let workspace = UUID()
        var requests = [ComponentClient.Payload]()
        let client = ComponentClient(area:nil) { payload in
            requests.append(payload)
            return .object([:])
        }
        let session = RecordNotificationSession(workspace:workspace,client:client,remote:false)
        _ = try await session.poll("authorized")
        #expect(try await session.canDeliver("legacy"))
        #expect(requests == [["action":.string("notices"), "workspace":.string(workspace.uuidString)]])
    }
}
