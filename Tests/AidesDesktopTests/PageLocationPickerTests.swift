import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct PageLocationPickerTests {
    typealias J = ComponentJSON

    @MainActor final class Fixture {
        let workspace = UUID(), area = UUID(), page = UUID(), binding = UUID(), host = UUID(), epoch = UUID()
        let handle = String(repeating:"a",count:64)
        var revision = "1"
        var current = true
        var calls = [FileLocationRequest]()
        let item = FileLocationItem(id:"ticket",name:"résumé.pdf",kind:"file",version:"v1",size:86,actions:[.select])
        let second = FileLocationItem(id:"second",name:"a.pdf",kind:"file",version:"v2",size:90,actions:[.select])
        let listing = J.object(["items":.array([]),"directory":.string("original-directory")])
        var blocked: FileLocationAction?
        var suspended: CheckedContinuation<FileLocationReply,Never>?

        var grant: PageLocationGrant {
            .init(scope:.init(workspace:workspace,area:area,project:nil),page:page,binding:binding,
                  host:host,epoch:epoch,source:"files",listing:listing)
        }
        func root(page: UUID? = nil, binding: UUID? = nil, host: UUID? = nil,
                  provider: FileLocationProvider = .host, project: UUID? = nil) -> FileLocation {
            .init(reference:.init(workspace:workspace,area:area,project:project,page:page ?? self.page,
                                  binding:binding ?? self.binding,revision:revision),provider:provider,
                  name:"PDF",device:host ?? self.host,root:"Reports",status:.available,actions:[.select,.browse])
        }
        func picker() -> PageLocationPicker {
            PageLocationPicker(grant, valid:{ self.current }) { [self] request in
                calls.append(request)
                guard let action = request.action else {
                    return .init(status:.available,locations:[root(binding:UUID()),root(binding:UUID(),provider:.webdav),root()])
                }
                if action == blocked { return await withCheckedContinuation { suspended = $0 } }
                guard request.reference == root().reference else { return .init(status:.expired) }
                if action == .browse {
                    return request.offset == 0 ? .init(status:.available,items:[item],next:77) :
                        .init(status:.available,items:[second])
                }
                guard action == .select, request.destination == page.uuidString, request.item == item.id else {
                    throw ServerError.invalidResponse
                }
                return .init(status:.available,selection:handle)
            }
        }
    }

    @Test func selectsOneFileAndPreservesSeparateOutput() async throws {
        let f = Fixture(), model = f.picker()
        await model.load()
        #expect(model.visible == [f.item])
        #expect(await model.choose(f.second) == nil)
        await model.load(more:true)
        #expect(model.visible == [f.second,f.item])
        model.search = "rés"
        #expect(model.visible == [f.item])
        let selected = try #require(await model.choose(f.item))
        #expect(f.calls.map(\.action) == [nil,.browse,nil,.browse,.select])
        #expect(f.calls[3].offset == 77 && f.calls[4].destination == f.page.uuidString)
        #expect(selected.row.text("handle") == f.handle && selected.row["directory"] == nil)
        var picks = PageLocationPicks()
        picks.set(selected,source:"files",field:"fileA")
        let source = ["files":f.listing]
        let shown = picks.project(source,epoch:f.epoch)
        #expect(shown["files"]?["directory"] == f.listing["directory"])
        #expect(shown["files"]?.items("items") == [selected.row])
        #expect(picks.project(source,epoch:UUID()) == source)
        #expect(picks.project([:],epoch:f.epoch).isEmpty)
        #expect(picks.row(f.grant,field:"fileB") == nil)
        picks.set(nil,source:"files",field:"fileA")
        #expect(picks.project(source,epoch:f.epoch) == source)
    }

    @Test func rejectLookalikesAndReplacements() async throws {
        let f = Fixture(), model = f.picker()
        for wrong in [f.root(page:UUID()),f.root(host:UUID()),f.root(binding:UUID()),f.root(provider:.apple),f.root(project:UUID())] {
            #expect(throws:ServerError.self) { try f.grant.root(.init(status:.available,locations:[wrong])) }
        }
        await model.load()
        f.revision = "2"
        await model.load(more:true)
        #expect(model.directory == nil && model.notice != nil)
        #expect(f.calls.filter { $0.action == .browse }.count == 1)
        await model.load()
        f.revision = "3"
        #expect(await model.choose(f.item) == nil)
        #expect(model.directory == nil && model.notice != nil)
        await model.load()
        f.revision = "4"
        await model.revalidate()
        #expect(model.directory == nil && model.visible.isEmpty)
    }

    @Test(arguments:["cancel","offline","malformed"])
    func discardLateResponse(_ scenario: String) async throws {
        let f = Fixture(), model = f.picker()
        await model.load()
        f.blocked = .select
        let request = Task { await model.choose(f.item) }
        for _ in 0..<1000 where f.suspended == nil { await Task.yield() }
        try #require(f.suspended != nil)
        if scenario == "cancel" { model.clear() }
        if scenario == "offline" { f.current = false }
        f.suspended?.resume(returning:.init(status:.available,selection:scenario == "malformed" ? "/tmp/not-a-token" : f.handle))
        #expect(await request.value == nil)
        #expect(model.visible.isEmpty)
    }
}
