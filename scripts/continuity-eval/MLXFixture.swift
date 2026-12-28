// The normal test launcher belongs to Xcode. MLXRuntime requires mlx.metallib
// next to the executable, so run the same filtered test with a private launcher.
private struct MLXExperiment {
    struct Options: Decodable {
        let directory: String
        let revision: String
        let window: Int
    }

    let catalog: URL
    let artifact: LocalModelArtifact
    let window: Int

    static func relaunchIfNeeded(in root: URL, probe: String, denyNetwork: Bool = false) throws -> Bool {
        let executable = try #require(Bundle.main.executableURL).resolvingSymlinksInPath()
        let helper = root.appending(path: "swiftpm-testing-helper")
        if executable.path == helper.path { return false }
        guard executable.lastPathComponent == helper.lastPathComponent,
              CommandLine.arguments.contains("--test-bundle-path"),
              CommandLine.arguments.contains(where: { $0.contains(probe) })
        else { throw StorageError("MLX evaluation requires the filtered macOS SwiftPM testing helper.") }
        try FileManager.default.copyItem(at: executable, to: helper)
        let process = Process()
        let arguments = Array(CommandLine.arguments.dropFirst())
        if denyNetwork {
            // macOS clears DYLD_* when launching sandbox-exec. Set only
            // XCTest's two search paths inside the restricted child, using
            // the Xcode installation that already loaded this test bundle.
            let path = executable.path
            guard let tools = path.range(of: "/Contents/Developer/Toolchains/", options: .backwards),
                  !path.contains(":") else {
                throw StorageError("Run offline QA with the Xcode SwiftPM testing helper.")
            }
            let platform = String(path[..<tools.lowerBound]) + "/Contents/Developer/Platforms/MacOSX.platform/Developer"
            let frameworks = platform + "/Library/Frameworks"
            let libraries = platform + "/usr/lib"
            guard FileManager.default.isReadableFile(atPath: frameworks + "/XCTest.framework/XCTest"),
                  FileManager.default.isReadableFile(atPath: frameworks + "/Testing.framework/Testing"),
                  FileManager.default.isReadableFile(atPath: libraries + "/libXCTestSwiftSupport.dylib") else {
                throw StorageError("Missing Xcode testing frameworks for isolated QA.")
            }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            process.arguments = ["-p", "(version 1)(allow default)(deny network*)", "/usr/bin/env",
                "DYLD_FRAMEWORK_PATH=" + frameworks, "DYLD_LIBRARY_PATH=" + libraries, helper.path] + arguments
        } else {
            process.executableURL = helper
            process.arguments = arguments
        }
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            if denyNetwork {
                throw StorageError("Isolated QA failed. Check sandbox-exec and the test logs. No unsandboxed retry.")
            }
            throw StorageError("The private MLX test runner failed.")
        }
        return true
    }

    // Foundation may shorten /private/var to /var even after resolving
    // symlinks. Canonicalize directories only, never the pinned leaf.
    private static func physicalDirectory(_ directory: URL) throws -> String {
        guard let path = realpath(directory.path, nil) else {
            throw StorageError("Cannot resolve the MLX snapshot directory.")
        }
        defer { free(path) }
        return String(cString: path)
    }

    init(options: Options, root: URL) throws {
        let source = URL(fileURLWithPath: options.directory, isDirectory: true)
        let matching = LocalModelCatalog.artifacts.values.filter { $0.revision == options.revision }
        guard let capacity = try root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              capacity >= 4 * 1024 * 1024 * 1024 else {
            throw StorageError("Less than 4 GiB free for the private MLX snapshot.")
        }
        guard matching.count == 1, let item = matching.first else {
            throw StorageError("Expected one catalog entry for the model revision.")
        }
        guard (512...item.variant.contextLength).contains(options.window) else {
            throw StorageError("Requested window \(options.window) is outside 512...\(item.variant.contextLength) for \(item.variant.id).")
        }
        guard LocalModelDownload.isComplete(item, in: source) else {
            throw StorageError("Use a complete Aides model snapshot.")
        }
        window = options.window
        artifact = item
        // restoreProfiles() maintains installation state. Never point it at
        // the original cache. Clone only the pinned files, once per corpus.
        catalog = root.appending(path: "catalog", directoryHint: .isDirectory)
        let destination = catalog.appending(path: item.variant.id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let origin = try Self.physicalDirectory(source)
        let target = try Self.physicalDirectory(destination)
        for name in item.files.map(\.name) + [".aides-ready"] {
            let from = origin + "/" + name
            let to = target + "/" + name
            guard clonefile(from, to, UInt32(CLONE_NOFOLLOW_ANY)) == 0 else {
                throw StorageError("A same-volume APFS clone is required (errno \(errno)). No copy fallback.")
            }
        }
        guard LocalModelDownload.isComplete(item, in: destination) else {
            throw StorageError("The private model snapshot is incomplete.")
        }
        try LocalModelDownload.verifyReviewer(item, in: destination)
    }
}
