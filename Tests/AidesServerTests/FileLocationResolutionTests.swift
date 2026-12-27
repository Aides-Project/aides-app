#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FileLocationResolutionTests {
    @Test func authorizedNativeLocationsWithoutFilesPackage() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root)
        var state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        func locations() throws -> [FileLocation] {
            try state.fileLocations(workspace:workspace, area:f.page.area, project:nil, device:f.second,
                                    desktops:[]).map(\.location)
        }
        let location = try #require(try locations().first)
        #expect(location.reference.page == f.page.id)
        #expect(location.provider == .host)
        #expect(location.root == "folder")
        #expect(location.actions == [.browse, .select, .create])
        let data = String(decoding:try JSONEncoder().encode(location), as:UTF8.self)
        #expect(!data.contains(root.lastPathComponent))
        #expect(!data.contains("file://"))
        let i = try #require(state.bindings?.firstIndex(where:{ $0.id == location.reference.binding }))
        state.bindings?[i].generation = UUID()
        #expect(try locations().first?.reference != location.reference)
        state.bindings?[i].projects = [UUID()]
        #expect(try locations().isEmpty)
        state.bindings?[i].projects = []
        state.components.pausedAreas = [f.page.area]
        #expect(try locations().isEmpty)
        state.components.pausedAreas = nil
        state.bindings?[i].enabled = false
        #expect(try locations().isEmpty)
        state.bindings?[i].enabled = true
        #expect(try !locations().isEmpty)
        let members = state.components.areaMembers
        state.components.areaMembers = [:]
        #expect(try locations().isEmpty)
        state.components.areaMembers = members
        #expect(try !locations().isEmpty)
        state.devices?.host = f.second
        #expect(try locations().isEmpty)
        #expect(throws:(any Error).self) {
            try state.fileLocations(workspace:UUID(),area:f.page.area,project:nil,device:f.second,desktops:[])
        }
    }

    @Test func directoryMembershipAndActions() throws {
        let allowed = Set(FileLocationAction.allCases)
        let row = CJ.object(["name":.string("Report"),"kind":.string("file"),"etag":.string(""),
                             "path":.string("Books/Report"),"code":.int(200)])
        let item = try ResolvedLocationItem(row:row,provider:.webdav,folder:"Books",allowed:allowed)
        #expect(!item.actions.contains(.read))
        #expect(!item.actions.contains(.move))
        for other in ["", "Other", "books", "Books/Child", "../Books"] {
            #expect(throws:(any Error).self) {
                try ResolvedLocationItem(row:row,provider:.webdav,folder:other,allowed:allowed)
            }
        }
        let cloud = CJ.object(["name":.string("Report"),"kind":.string("file"),"id":.id(UUID()),
                               "version":.string("etag"),"status":.string("cloudOnly"),"size":.int(1)])
        let metadata = try ResolvedLocationItem(row:cloud,provider:.apple,folder:"",allowed:allowed)
        #expect(metadata.actions.contains(.download))
        #expect(metadata.actions.isDisjoint(with:[.read,.open,.preview,.create,.browse]))
        let drive = CJ.object(["title":.string("Report"),"type":.string("file"),"id":.string("id"),
                               "path":.string("root/evil"),"version":.string("etag")])
        #expect(throws:(any Error).self) {
            try ResolvedLocationItem(row:drive,provider:.onedrive,folder:"root",allowed:allowed)
        }
        for name in [".","..","/etc","nested/child","a\\b","\u{202e}txt","\n",""] {
            #expect(!ResolvedLocationItem.leaf(name))
        }
    }

    @Test func selectedMacActionsRequireSupportedSizesAndFreshCloudState() throws {
        let allowed: Set<FileLocationAction> = [.details, .preview, .read, .download]
        func row(_ state: String, size: Int?, kind: String = "file") -> CJ {
            var fields: [String:CJ] = ["name":.string("Report.txt"),"kind":.string(kind),"id":.string("handle"),
                                       "version":.string("same-version"),"status":.string(state)]
            fields["size"] = size.map(CJ.int)
            return .object(fields)
        }
        func resolve(_ state: String, _ size: Int?, _ kind: String = "file") throws -> ResolvedLocationItem {
            try .init(row:row(state,size:size,kind:kind),provider:.apple,folder:"",allowed:allowed)
        }
        for state in ["cloudOnly", "downloading"] {
            #expect(try resolve(state, 512 << 20).actions == [.details,.download])
            #expect(try resolve(state, (512 << 20) + 1).actions == [.details])
            #expect(try resolve(state, nil).actions == [.details])
            #expect(try resolve(state, nil, "package").actions == [.details])
        }
        for state in ["local", "synced", "pendingUpload"] {
            #expect(try resolve(state, FileCopyPlan.maximumBytes).actions == [.details,.preview,.read])
            #expect(try resolve(state, FileCopyPlan.maximumBytes + 1).actions == [.details,.preview])
            #expect(try resolve(state, nil).actions == [.details])
        }
        for state in ["unknown", "conflict", "error", "newState"] {
            #expect(try resolve(state, 10).actions == [.details])
        }
        let selected = try resolve("synced", 10)
        let same = try FileLocationProjection.detail(row("synced",size:10),provider:.apple,item:selected,action:.details,ticket:"ticket")
        #expect(same.items == [selected.visible(id:"ticket")])
        for change in [row("conflict",size:10), row("cloudOnly",size:10), row("synced",size:11)] {
            #expect(throws:ComponentAdapterError.conflict) {
                try FileLocationProjection.detail(change,provider:.apple,item:selected,action:.details,ticket:"ticket")
            }
        }
    }

    @Test func ticketsBoundToLiveIdentityAndDevice() async throws {
        let ref = FileLocationReference(workspace:UUID(),area:UUID(),page:UUID(),binding:UUID(),revision:"1")
        let newRef = FileLocationReference(workspace:ref.workspace,area:ref.area,page:ref.page,binding:ref.binding,revision:"2")
        let device = UUID()
        let value = CJ.object(["name":.string("Folder"),"kind":.string("folder"),"id":.id(UUID()),"version":.string("1")])
        let item = try ResolvedLocationItem(row:value,provider:.apple,folder:"",allowed:[.browse])
        for lifetime in [Duration.seconds(60),.zero] {
            var cache = FileLocationTickets(lifetime:lifetime)
            let rows = try cache.issue([item],reference:ref,device:device)
            let token = try #require(rows.first?.id)
            #expect(token != value["id"]?.stringValue)
            if lifetime > .zero {
                #expect(try cache.resolve(token,reference:ref,device:device) == item)
            } else {
                #expect(throws:ComponentAdapterError.denied) { try cache.resolve(token,reference:ref,device:device) }
            }
            #expect(throws:ComponentAdapterError.denied) { try cache.resolve(token,reference:newRef,device:device) }
            #expect(throws:ComponentAdapterError.denied) { try cache.resolve(token,reference:ref,device:UUID()) }
            var copy = cache
            copy.revoke([ref.binding])
            #expect(copy.isEmpty)
            #expect(!cache.isEmpty)
            cache.revoke([ref.page])
            #expect(cache.isEmpty)
        }
    }
}
#endif
