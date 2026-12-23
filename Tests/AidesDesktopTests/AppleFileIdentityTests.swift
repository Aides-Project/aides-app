import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AppleFileIdentityTests {
    @Test func validationFollowsTheUsersItemOnly() throws {
        let fs = FileManager.default
        let root = URL(filePath: "/private/tmp").appending(path: UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        let folder = root.appending(path: "Reports")
        let file = folder.appending(path: "one.txt")
        try fs.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("selected".utf8).write(to: file)
        let choice = try AppleFileChain(root: root, protected: [])
        let selected = try choice.child("Reports").child("one.txt")
        try selected.validate(protected: [])
        #expect(selected.item.kind == .file)
        #expect(throws: AppleFailure.unauthorized) { try selected.validate(protected: [folder.path]) }
        #expect(throws: AppleFailure.unauthorized) { try AppleFileChain(root: file, protected: [folder.path]) }
        #expect(throws: AppleFailure.invalid) { try choice.child("../one.txt") }
        #expect(throws: AppleFailure.invalid) { try choice.child("x/y") }
        #expect(throws: AppleFailure.invalid) { try choice.child(".hidden") }
        try fs.moveItem(at: file, to: folder.appending(path: "old.txt"))
        try Data("replacement".utf8).write(to: file)
        #expect(throws: AppleFailure.conflict) { try selected.validate(protected: []) }
        let next = try choice.child("Reports").child("one.txt")
        try fs.moveItem(at: folder, to: root.appending(path: "Before"))
        try fs.createDirectory(at: folder, withIntermediateDirectories: false)
        try fs.moveItem(at: root.appending(path: "Before/one.txt"), to: file)
        #expect(throws: AppleFailure.conflict) { try next.validate(protected: []) }
    }

    @Test func rejectsLinksAndOpaquePackages() throws {
        let fs = FileManager.default
        let root = URL(filePath: "/private/tmp").appending(path: UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        let package = root.appending(path: "Example.app")
        let file = package.appending(path: "sample")
        try fs.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("content".utf8).write(to: file)
        let choice = try AppleFileChain(root: root, protected: [])
        let selected = try choice.child("Example.app")
        #expect(selected.item.kind == .package)
        #expect(throws: AppleFailure.invalid) { try selected.child("sample") }
        try fs.createSymbolicLink(at: root.appending(path: "Alias"), withDestinationURL: package)
        #expect(throws: AppleFailure.unauthorized) { try choice.child("Alias") }
        #expect(throws: AppleFailure.unauthorized) {
            try AppleFileChain(root: root.appending(path: "Alias/sample"), protected: [])
        }
        try fs.linkItem(at: file, to: root.appending(path: "Hard"))
        #expect(throws: AppleFailure.unauthorized) { try choice.child("Hard") }
    }

    @Test func labelsDoNotInferProvidersFromNames() {
        #expect(AppleFileLocation.classify(ubiquitous: true, mounted: false, syncFolder: true) == .iCloud)
        #expect(AppleFileLocation.classify(ubiquitous: false, mounted: true, syncFolder: false) == .mounted)
        #expect(AppleFileLocation.classify(ubiquitous: false, mounted: false, syncFolder: true) == .synced)
        #expect(AppleFileLocation.classify(ubiquitous: false, mounted: false, syncFolder: false) == .local)
    }
}
