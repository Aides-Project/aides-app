#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountRecoveryTests {
    @Test func pinsSettingsAndEnabledIntentAcrossRetirement() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let fixture = try await AccountFixture(root)
        let account = try await fixture.connect()
        let (first,page) = try await fixture.bind(account,in:fixture.area)
        let (second,_) = try await fixture.bind(account,in:fixture.second)
        var state = await fixture.service.store.snapshot()
        let index = try #require(state.bindings?.firstIndex { $0.id == second.id })
        state.bindings?[index].enabled = false
        let snapshot = try AccountRecovery(account.id,state:state)
        let data = try JSONEncoder().encode(snapshot)
        #expect(data.range(of:Data("synthetic-access".utf8)) == nil)
        let record = try AccountRecovery(from:CJ.encoding(snapshot))
        #expect(record.choices.count == 2)
        let choice = try #require(record.choices.first { $0.id == first.id })
        #expect(choice.enabled && choice.pages[page.id] == page.version)
        #expect(record.choices.first { $0.id == second.id }?.enabled == false)
        state.retireAccount(account.id)
        let retired = try #require(state.bindings?.first { $0.id == first.id })
        #expect(choice.matches(retired,state:state))
        var edited = retired
        edited.version += 1
        #expect(!choice.matches(edited,state:state))
        edited = retired
        edited.projects = [UUID()]
        #expect(!choice.matches(edited,state:state))
        var changed = try #require(state.components.settings[first.id]?.objectValue)
        changed["resources"] = .array([.string("other/drive")])
        state.components.settings[first.id] = .object(changed)
        #expect(!choice.matches(retired,state:state))
    }

    @Test func narrowingAllowsReadOnlyWithoutRegrantingWriteOrAgent() {
        let old: Set<String> = ["drive.read","drive.write","drive.agent"]
        func allowed(_ name: String, agent: Bool = false) -> Bool {
            let op = CJ.object(["id":.string(name),"execution":.object(["adapter":.string("host"),
                "capability":.string("service"),"profile":.object(["id":.string("onedrive")])])])
            return AccountRecovery.permits(op,old:old,new:["drive.read"],agent:agent)
        }
        #expect(allowed("browse"))
        #expect(!allowed("rename"))
        #expect(!allowed("browse",agent:true))
        #expect(!allowed("unknown"))
    }
}
#endif
