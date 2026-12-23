import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HabitsNoticeTests {
    private static var archive: String? { ProcessInfo.processInfo.environment["AIDES_HABITS_ARCHIVE"] }

    @Test(.enabled(if: archive != nil))
    func rollingWindowRereadsOnlyScheduledRecords() async throws {
        let url = URL(fileURLWithPath:try #require(Self.archive))
        let package = try ComponentArchive.unpack(Data(contentsOf:url))
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try AidesServer.Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path,
            "AIDES_MODEL_CACHE_DIR":root.appending(path:"models").path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:host.directory)
        var state = await service.store.snapshot()
        let area = Area(name:"Synthetic",icon:.book,sortOrder:0)
        let device = PairedDevice(name:"Synthetic"), peer = PairedDevice(name:"Other")
        state.app.areas.append(area)
        state.app.devices += [device,peer]
        try registry.install(package,state:&state)
        let install = try #require(state.installed?.keys.first)
        let dataset = try #require(try state.editDataset(.object(["action":.string("createDataset"),"area":.id(area.id),
            "installation":.string(install),"entry":.string("habits"),"name":.string("Synthetic")]),in:registry)["dataset"]?.uuid)
        try state.saveBinding(.object(["area":.id(area.id),"installation":.string(install),"entry":.string("habits"),
            "kind":.string("connector"),"dataset":.id(dataset),"operations":.array([.string("records")])]),registry:registry)
        let connector = try #require(state.bindings?.last)
        let page = CJ.object(["area":.id(area.id),"installation":.string(install),"entry":.string("habits"),
                             "kind":.string("view"),"connector":.id(connector.id)])
        try state.saveBinding(page,registry:registry)
        let view = try #require(state.bindings?.last)
        try state.editAutomation(.object(["action":.string("automate"),"trigger":.string("record"),"name":.string("Synthetic"),
            "binding":.id(connector.id),"operation":.string("records"),"notice":.string("due"),"target":.id(device.id),
            "time":.string("07:00"),"timeZone":.string("UTC"),"budget":.int(30),"input":.object([:])]),device:device.id)
        let id = try #require(state.components.rules.keys.first)
        let workspace = try #require(state.workspaceID)
        let poll = CJ.object(["action":.string("notices"),"workspace":.id(workspace)])
        func row(_ day: Int) -> CJ {
            let date = "2040-03-" + String(format:"%02d",day)
            return .object(["id":.string("walk."+date),"kind":.string("day"),"owner":.string("walk"),"title":.string("Private"),
                "version":.int(1),"date":.string(date),"time":.string("09:00"),"zone":.string("America/New_York"),"alarm":.bool(true)])
        }
        let last = try #require(NoticePlan.date(day:"2040-03-14",time:"09:00",zone:"America/New_York"))
        state.components.datasets[dataset]?.records["records"] = (1...14).map(row)
        try state.advanceNotices(id,now:last-1)
        func ended(_ state:ServerState, _ receiver:UUID) -> CJ? {
            state.automationProjection(state.components.rules[id] ?? .null,device:receiver)?["noUpcomingRecords"]
        }
        #expect(ended(state,device.id) == nil)
        try state.advanceNotices(id,now:last)
        #expect(ended(state,device.id) == .bool(true))
        #expect(ended(state,peer.id) == nil)
        let deliveries = try state.notices(poll,device:device.id,now:last)["items"]?.list ?? []
        try #require(deliveries.count == 1 && deliveries.first?["title"] == .string(""))
        let click = CJ.object(["action":.string("openNotice"),"workspace":.id(workspace),"event":try #require(deliveries[0]["event"])])
        let target = try state.notices(click,device:device.id,now:last)
        #expect(target["view"] == .id(view.id) && target["record"] == row(14)["id"])
        var ambiguous = state
        try ambiguous.saveBinding(page,registry:registry)
        #expect(throws:(any Error).self) { try ambiguous.notices(click,device:device.id,now:last) }
        let revision = state.components.datasets[dataset]?.revision
        let next = last + 86400
        try state.advanceNotices(id,now:next)
        #expect(try state.notices(poll,device:device.id,now:next)["items"]?.list.isEmpty == true)
        #expect(state.components.datasets[dataset]?.revision == revision)
        #expect(state.components.datasets[dataset]?.records["records"]?.count == 14)
        // Simulate the new records committed by the next approved save.
        state.components.datasets[dataset]?.records["records"] = (15...28).map(row)
        state.components.datasets[dataset]?.revision += 1
        #expect(ended(state,device.id) == nil)
        try state.advanceNotices(id,now:next+5)
        #expect(try state.notices(poll,device:device.id,now:next+5)["items"]?.list.count == 1)
        try state.recoverAutomations()
        #expect(try state.notices(poll,device:device.id,now:next+7)["items"]?.list.isEmpty == true)
        #expect(ended(state,device.id) == nil)
    }
}
