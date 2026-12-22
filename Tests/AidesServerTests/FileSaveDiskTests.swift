import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FileSaveDiskTests {
    @Test func atomicSwapAndNoClobber() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try LocalImport.makeDirectory(root)
        let original = root.appending(path: "item.txt"), data = Data("after".utf8)
        try Data("before".utf8).write(to: original)
        let pin = try ComponentFilePin.choose(original, directory: false)
        try pin.withParent { fd in
            let draft = try FileSaveDisk.Draft(parent: fd)
            defer { draft.discard() }
            try draft.write(data)
            #expect(throws: ComponentAdapterError.conflict) { try draft.verify(size: data.count, digest: "wrong") }
            let stamp = try draft.verify(size: data.count, digest: ComponentAdapterHost.digest(data))
            #expect(throws: ComponentAdapterError.conflict) {
                try draft.install(parent: fd, name: "ITEM.txt", verified: stamp, replacing: nil)
            }
            try draft.install(parent: fd, name: "item.txt", verified: stamp, replacing: pin)
        }
        #expect(try Data(contentsOf: original) == data)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["item.txt"])
        #expect(throws: (any Error).self) { try pin.withParent { _ in } }
    }

    @Test func replacedOriginalAndLinkedOutputSurvive() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try LocalImport.makeDirectory(root)
        let original = root.appending(path: "item.txt"), data = Data("replacement".utf8)
        try Data("before".utf8).write(to: original)
        let pin = try ComponentFilePin.choose(original, directory: false)
        try pin.withParent { fd in
            let draft = try FileSaveDisk.Draft(parent: fd)
            defer { draft.discard() }
            let stamp = try draft.verify(size: 0, digest: ComponentAdapterHost.digest(Data()))
            try data.write(to: original, options: .atomic)
            #expect(throws: ComponentAdapterError.conflict) {
                try draft.install(parent: fd, name: "item.txt", verified: stamp, replacing: pin)
            }
            try FileManager.default.createSymbolicLink(at: root.appending(path: "alias"), withDestinationURL: original)
            #expect(throws: ComponentAdapterError.conflict) {
                try draft.install(parent: fd, name: "alias", verified: stamp, replacing: nil)
            }
        }
        #expect(try Data(contentsOf: original) == data)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["alias","item.txt"])
    }
}
