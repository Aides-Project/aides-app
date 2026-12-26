import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

@Test func bundledSceneResourcesVerifyAndTamperingFailsClosed() throws {
    let source = try CanvasSceneResources.source(in: Bundle.module)
    #expect(source.contains("globalThis.sceneHost"))
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bundle", isDirectory: true)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let names = ["Three.js", "CanvasScene.js", "Three-License.txt"]
    for name in names {
        let item = try #require(Bundle.module.url(forResource: name, withExtension: nil))
        try files.copyItem(at: item, to: folder.appendingPathComponent(name))
    }
    let bundle = try #require(Bundle(url: folder))
    #expect(try CanvasSceneResources.source(in: bundle) == source)
    for name in names {
        let url = folder.appendingPathComponent(name)
        let original = try Data(contentsOf: url)
        try files.removeItem(at: url)
        #expect(throws: SceneFailure.resources) { try CanvasSceneResources.source(in: bundle) }
        try (original + Data([10])).write(to: url)
        #expect(throws: SceneFailure.resources) { try CanvasSceneResources.source(in: bundle) }
        try original.write(to: url)
    }
}

@MainActor
@Test func sceneControllerRejectsInvalidFramesBeforeWebKitAndNoExportAfterStop() async {
    let controller = CanvasSceneController()
    let view = NSView()
    controller.display(.object(["shader": .string("untrusted")]), paused: false, in: view)
    #expect(controller.failure == .invalid)
    #expect(view.subviews.isEmpty)
    controller.stop()
    #expect(controller.failure == nil)
    #expect(!controller.ready)
    #expect(await (try? controller.png()) == nil)
}
