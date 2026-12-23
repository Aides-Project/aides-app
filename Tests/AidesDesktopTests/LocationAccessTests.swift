import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct LocationAccessTests {
    private let scope = LocationScope(workspace:UUID(), area:UUID(), project:nil)
    private func root(_ status: FileLocationStatus = .available, area: UUID? = nil, project: UUID? = nil) -> FileLocation {
        let id = FileLocationReference(workspace:scope.workspace, area:area ?? scope.area, project:project,
                                       page:UUID(), binding:UUID(), revision:"1")
        return .init(reference:id, provider:.onedrive, name:"Work", account:"School", root:"Reports",
                     status:status, actions:status == .available ? Set(FileLocationAction.allCases) : [])
    }

    @Test func sameNamesRemainSeparateAndScopeIsExact() throws {
        let rows = [root(),root(),root(.paused),root(.offline),root(.expired)]
        #expect(try scope.authorized(.init(status:.available, locations:rows)) == rows)
        for invalid in [[rows[0],rows[0]], [root(area:UUID())], [root(project:UUID())]] {
            #expect(throws:ServerError.self) { try scope.authorized(.init(status:.available, locations:invalid)) }
        }
        #expect(throws:ServerError.self) { try LocationDirectory(rows[2]).request(.browse) }
    }

    @Test func boundTicketsAndCurrentFolderOnly() throws {
        var directory = LocationDirectory(root())
        let folder = FileLocationItem(id:"A", name:"Folder", kind:"folder", version:"1", actions:[.browse,.mkdir])
        let file = FileLocationItem(id:"B", name:"Summary", kind:"file", version:"1", size:15,
                                    actions:[.move,.preview,.read,.select])
        directory.reset(search:"Résumé")
        try directory.append(.init(status:.partial, items:[folder], next:50), offset:0)
        #expect(throws:ServerError.self) { try directory.request(.browse, offset:20) }
        let more = try directory.request(.browse, offset:50)
        #expect(more.query == "Résumé")
        #expect(more.reference == directory.location.id)
        try directory.append(.init(status:.available, items:[file]), offset:50)
        #expect(directory.partial)
        #expect(LocationSort.size.order(directory.items) == [file,folder])
        #expect(throws:ServerError.self) { try directory.request(.rename, item:file, name:"new") }
        #expect(throws:ServerError.self) { try directory.request(.read, item:file) }
        #expect(throws:ServerError.self) { try directory.request(.select, item:file) }
        #expect(try directory.request(.preview, item:file, offset:2).item == file.id)
        try directory.move(file)
        #expect(throws:ServerError.self) { try directory.request(.move) }
        try directory.enter(folder)
        #expect(directory.items.isEmpty && directory.next == nil && directory.query.isEmpty && !directory.partial)
        #expect(try directory.request(.browse).item == folder.id)
        let move = try directory.request(.move)
        #expect(move.item == file.id && move.destination == folder.id)
        try directory.move(nil)
        #expect(throws:ServerError.self) { try directory.request(.preview, item:file, offset:1) }
        for name in ["", "..", "../a", "a\\b", "a\u{202e}b", "a\n", String(repeating:"a",count:256)] {
            #expect(throws:ServerError.self) { try directory.request(.mkdir, name:name) }
        }
        #expect(try directory.request(.mkdir, name:"Archive").item == folder.id)
        try directory.back(to:0)
        #expect(try directory.request(.browse).item == nil)
    }

    @Test func rejectRepeatedTicketsAndPaginationLoops() throws {
        var directory = LocationDirectory(root())
        let row = FileLocationItem(id:"one", name:"Reports", kind:"folder", version:"1", actions:[.browse])
        try directory.append(.init(status:.available, items:[row], next:1), offset:0)
        #expect(throws:ServerError.self) { try directory.append(.init(status:.available, items:[row]), offset:1) }
        #expect(throws:ServerError.self) { try directory.append(.init(status:.partial, next:1), offset:1) }
        #expect(directory.items == [row])
    }

    @Test func grapherPageCannotListOtherLocationsOrSwitchToAnotherBinding() throws {
        let page = UUID(), connector = UUID()
        var restricted = scope
        restricted.grapher = .init(page:page.uuidString,connector:connector.uuidString)
        func graph(_ view:UUID, _ link:UUID, actions:Set<FileLocationAction> = [.browse,.grapher]) -> FileLocation {
            let ref = FileLocationReference(workspace:scope.workspace,area:scope.area,page:view,binding:link,revision:"rev")
            return .init(reference:ref,provider:.apple,name:"Graph",device:UUID(),root:"A.gcx",
                         status:actions.isEmpty ? .offline : .available,actions:actions)
        }
        let original = graph(page,connector)
        let others = [graph(UUID(),connector),graph(page,UUID()),root()]
        let reply = FileLocationReply(status:.available,locations:others+[original])
        #expect(try scope.authorized(reply) == others+[original])
        #expect(try restricted.authorized(reply) == [original])
        #expect(try restricted.authorized(.init(status:.available,locations:others)).isEmpty)
        let offline = graph(page,connector,actions:[])
        #expect(try restricted.authorized(.init(status:.available,locations:[offline])) == [offline])
        let expanded = graph(page,connector,actions:[.browse,.open])
        #expect(try restricted.authorized(.init(status:.available,locations:[expanded])).isEmpty)
    }

    @Test func nativeOperationsOnly() {
        func op(_ id:String, _ profile:String, capability:String = "file") -> ComponentJSON {
            .object(["id":.string(id),"availability":.array([.string("view")]),"execution":.object([
                "adapter":.string("host"),"version":.number(1),"capability":.string(capability),
                "action":.string(id == "files" ? "list" : "read"),"profile":.object(["id":.string(profile)])
            ])])
        }
        let device = op("browse","apple.files",capability:"apple")
        let grapher = op("grapher","apple.files",capability:"apple")
        let execute = grapher.updating("execution",grapher["execution"]?.updating("action",.string("execute")))
        #expect(FilesPage(operations:[device]) == .device)
        #expect(FilesPage(operations:[device,execute]) == .grapher)
        #expect(FilesPage(operations:[device,grapher]) == .device)
        #expect(FilesPage(operations:[device,execute,op("details","apple.files",capability:"apple")]) == .device)
        #expect(FilesPage(operations:[device.updating("execution",nil)]) == nil)
        #expect(FilesPage(operations:[op("files",""),op("compare","compare"),op("plan","plan")]) == .organizer)
        #expect(FilesPage(operations:[op("files",""),op("preview","preview")]) == nil)
    }
}
