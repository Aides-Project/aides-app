import Foundation

/// Choose a single layout. A packaged app must never fall back to SwiftPM's
/// build-machine path (or its fatal error) when an installed resource is missing.
enum DesktopResources {
    static let root: URL? = {
        if Bundle.main.bundleURL.pathExtension == "app" {
            guard let parent = Bundle.main.resourceURL else { return nil }
            return root(in: parent.appending(component: "Aides_AidesDesktop.bundle"))
        }
        return root(in: Bundle.module.bundleURL)
    }()

    static func root(in bundle: URL) -> URL? {
        func directory(_ url: URL) -> Bool {
            (try? FileManager.default.attributesOfItem(atPath: url.path)[.type]) as? FileAttributeType == .typeDirectory
        }
        guard directory(bundle) else { return nil }
        let contents = bundle.appending(component: "Contents")
        if (try? FileManager.default.attributesOfItem(atPath: contents.path)) == nil { return bundle }
        let resources = contents.appending(component: "Resources")
        return directory(contents) && directory(resources) ? resources : nil
    }
}
