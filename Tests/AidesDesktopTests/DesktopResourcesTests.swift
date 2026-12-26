import Foundation
import Testing
@testable import AidesDesktop

struct DesktopResourcesTests {
    @Test func oneLayoutWithoutLinkedDirectories() throws {
        let manager = FileManager.default
        let bundle = manager.temporaryDirectory.appending(component: UUID().uuidString)
        try manager.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: bundle) }
        #expect(DesktopResources.root(in: bundle)?.path == bundle.path)
        let contents = bundle.appending(component: "Contents")
        try manager.createDirectory(at: contents, withIntermediateDirectories: false)
        #expect(DesktopResources.root(in: bundle) == nil)
        let resources = contents.appending(component: "Resources")
        try manager.createSymbolicLink(at: resources, withDestinationURL: bundle)
        #expect(DesktopResources.root(in: bundle) == nil)
        try manager.removeItem(at: resources)
        try manager.createDirectory(at: resources, withIntermediateDirectories: false)
        #expect(DesktopResources.root(in: bundle)?.path == resources.path)
    }
}
