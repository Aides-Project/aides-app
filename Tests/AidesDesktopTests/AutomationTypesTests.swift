import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AutomationTypesTests {
    @Test func descriptorRoundTripOnlyAcceptsExpectedKinds() throws {
        let literal = "\" & return & \"; # 🧾\n"
        let ref = AEObject.application.child(.document, .id(literal))
        let desc = try AutomationDescriptor.aeReference(ref)
        #expect(try AEReply(descriptor: desc).selector(.document) == .id(literal))
        #expect(try AEReply(descriptor: .aeList([desc])).selector(.document) == .id(literal))
        #expect(throws: AppleFailure.conflict) { try AEReply(descriptor: desc).selector(.note) }
        #expect(throws: AppleFailure.conflict) { try AEReply(descriptor: .aeList([desc, desc])).selector(.document) }
        #expect(throws: AppleFailure.invalid) { try AutomationDescriptor.aeReference(ref.child(.table, .index(0))) }
        #expect(try AutomationDescriptor.aeInsertion(ref, after: false).descriptorType == typeInsertionLoc)
        #expect(throws: AppleFailure.invalid) { try AEReply(descriptor: .null()).bool() }
        #expect(throws: AppleFailure.invalid) { try AutomationDescriptor.aeNumber(.nan) }
        #expect(throws: AppleFailure.tooLarge) { try AutomationDescriptor.aeText(literal, limit: 4) }
        #expect(try AEReply(descriptor: .aeInteger(12)).int() == 12)
        #expect(try AEReply(descriptor: .aeText(literal)).text() == literal)
    }

    @Test func filePinsRejectEscapesReplacementsAndOccupiedDestinations() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let copy = root.appendingPathComponent("Synthetic.pages")
        let output = root.appendingPathComponent("result.pdf")
        let alias = root.appendingPathComponent("Alias.pages")
        let ambiguous = root.appendingPathComponent("NotADeck.key")
        try Data("Synthetic non-presentation data".utf8).write(to: ambiguous)
        #expect(throws: AppleFailure.invalid) { try AutomationFiles([.document(ambiguous)], target: .keynote) }
        try Data([0x50, 0x4b, 0x03, 0x04, 4]).write(to: copy)
        let pins = try AutomationFiles([.document(copy), .output(output)], target: .pages)
        try pins.require(.document(copy), target: .pages)
        #expect(throws: AppleFailure.invalid) { try AutomationFiles([.document(copy)], target: .numbers) }
        try manager.createSymbolicLink(at: alias, withDestinationURL: copy)
        #expect(throws: AppleFailure.invalid) { try AutomationFiles([.document(alias)], target: .pages) }
        #expect(throws: AppleFailure.unauthorized) { try pins.require(.document(alias), target: .pages) }
        try manager.removeItem(at: alias)
        try manager.linkItem(at: copy, to: alias)
        #expect(throws: AppleFailure.invalid) { try pins.require(.document(copy), target: .pages) }
        try Data([0x50, 0x4b, 0x03, 0x04, 5]).write(to: copy, options: .atomic)
        #expect(throws: AppleFailure.conflict) { try pins.require(.document(copy), target: .pages) }
        try Data().write(to: output)
        #expect(throws: AppleFailure.conflict) { try pins.require(.output(output), target: .pages) }
        #expect(throws: AppleFailure.unsupported) { try AEExport.excel.details(.pages) }
    }

    @Test func stagedPictureCannotChangeInPlaceBeforeInsertion() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("Insertion.png")
        try Data([4, 5, 6]).write(to: image)
        let pins = try AutomationFiles([.image(image)], target: .keynote)
        try pins.require(.image(image), target: .keynote)
        let file = try FileHandle(forWritingTo: image)
        try file.write(contentsOf: Data([1, 2, 3]))
        try file.close()
        #expect(throws: AppleFailure.conflict) { try pins.require(.image(image), target: .keynote) }
    }

    @Test func selectionCannotReadNotesAndBindingCannotTraverseParents() {
        let folder = AEObject.application.child(.account, .id("a")).child(.folder, .id("f"))
        let note = folder.child(.note, .id("n"))
        let scope = AutomationNotes.folder(account: "a", folder: "f")
        #expect(AutomationNotes.selection.permits(folder.property(.name), counting: nil))
        #expect(!AutomationNotes.selection.permits(folder, counting: .note))
        #expect(!AutomationNotes.selection.permits(note, counting: nil))
        #expect(scope.permits(note.property(.plaintext), counting: nil))
        #expect(!scope.permits(note.property(.container).child(.note, .index(1)), counting: nil))
        #expect(!scope.permits(AEObject.application.child(.note, .id("n")), counting: nil))
        #expect(!scope.permits(folder.parent.child(.folder, .id("other")), counting: .note))
    }
}
