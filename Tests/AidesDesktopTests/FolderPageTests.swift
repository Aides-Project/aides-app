import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct FolderPageTests {
    @Test(arguments: [false, true])
    func independentPagesSurviveRestartAndDoNotAuthorizeReplacements(swapped: Bool) throws {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: "/private/tmp").appending(path: "aides-paging-" + UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let root = base.appending(path: "Selected"), ledger = base.appending(path: "ledger")
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for i in 1...130 {
            try Data(String(i).utf8).write(to: root.appending(path: String(format: "%03d.txt", i)))
        }
        let chat = Chat(title: "Synthetic", role: .task, areaID: UUID())
        let a = UUID(), b = UUID(), c = UUID(), target = swapped ? b : a
        let folder = try DeviceFolder(url: root, workspace: UUID(), device: target, chat: chat, protected: [ledger.path])
        let grant = folder.grant
        func page(_ caller: UUID, _ offset: Int, _ recheck: UUID? = nil) throws -> FolderPage {
            let query = FolderPageQuery(grant, chat: chat.id, offset: offset)
            return try folder.page(.init(requester: caller, query: query, rechecking: recheck),
                                   protected: [ledger.path], ledger: ledger)
        }
        let first = try page(a, 0), second = try page(b, 64), third = try page(c, 128)
        #expect(first.entries.count == 64 && first.entries.first?.name == "001.txt" && first.more)
        #expect(second.entries.count == 64 && second.entries.first?.name == "065.txt" && second.more)
        #expect(third.entries.count == 2 && third.entries.first?.name == "129.txt" && !third.more)
        #expect(!fm.fileExists(atPath: ledger.path))
        let wire = String(decoding: try AppJSON.encoder().encode(second), as: UTF8.self)
        #expect(!wire.contains(root.path) && !wire.contains("129.txt") && !wire.contains("bookmark"))
        for offset in [-1, 1, 4096, Int.max] {
            #expect(throws: (any Error).self) { try page(b, offset) }
        }
        let verified = try page(b, 64, second.probe.id)
        let source = verified.entries[0]
        let file = ledger.appending(path: "folder-pages.json")
        #expect(!(try String(contentsOf: file, encoding: .utf8)).contains("065.txt"))
        let reopened = try DeviceFolder(restoring: root, stamp: folder.rootStamp, grant: grant, protected: [ledger.path])
        func perform(_ action: FileAction, _ selected: FileEntry, _ caller: UUID,
                     _ id: UUID?) throws -> (DeviceFolder.Receipt, Data?) {
            let basis = FileBasis(run: UUID(), caller: caller, origin: b, grant: grant, policy: nil, action: action,
                                  steps: [.init(source: selected, name: action == .read ? selected.name : "new.txt")],
                                  inventoryPage: id)
            var ticket = FileTicket(basis, fingerprint: "fixture")
            ticket.status = .dispatched
            ticket.dispatch = UUID()
            ticket.approver = c
            return try reopened.execute(ticket, index: 0, payload: nil, protected: [ledger.path], ledger: ledger)
        }
        let proof = verified.probe.id
        #expect(try perform(.read, source, b, nil).0.result == .failed)
        #expect(try perform(.read, source, c, proof).0.result == .failed)
        #expect(try perform(.read, third.entries[0], b, proof).0.result == .failed)
        #expect(try perform(.read, source, b, proof).1 == Data("65".utf8))
        _ = try page(c, 0)
        _ = try page(a, 128)
        #expect(try perform(.rename, source, b, proof).0.result == .done)
        #expect(try Data(contentsOf: root.appending(path: "new.txt")) == Data("65".utf8))
        #expect(folder.grant == grant)
        try Data("replacement".utf8).write(to: root.appending(path: source.name))
        #expect(try perform(.read, source, b, proof).0.result == .failed)
        #expect(try page(b, 64).entries.first != source)
        try fm.moveItem(at: root, to: base.appending(path: "Previous"))
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        #expect(throws: (any Error).self) { try page(a, 0) }
    }
}
