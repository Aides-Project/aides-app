import AidesCore
import Darwin
import Foundation

/// A closed vocabulary for the host's private copy. No component argument
/// selects an executable, Git option, environment variable or revision grammar.
struct GitTool: Sendable {
    static let programs = ["/Library/Developer/CommandLineTools/usr/bin/git",
                           "/Applications/Xcode.app/Contents/Developer/usr/bin/git"]
    let root: URL
    let check: @Sendable () async throws -> Void

    private static func trusted(_ path: String) -> Bool {
        var url = URL(filePath: path)
        while url.path != "/" {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
                  info.st_mode & S_IFMT != S_IFLNK else { return false }
            url.deleteLastPathComponent()
        }
        return true
    }

    func run(_ arguments: [String], limit: Int = 512 << 10, timeout: Duration = .seconds(5),
             codes: Set<Int32> = [0]) async throws -> Data {
        try await check()
        guard let program = Self.programs.first(where: Self.trusted) else { throw ComponentAdapterError.unavailable }
        let fd = open(root.path, O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_RDONLY)
        guard fd >= 0 else { throw ComponentAdapterError.conflict }
        defer { close(fd) }
        let options = ["--no-pager", "--literal-pathspecs", "--no-replace-objects", "--git-dir=.git", "--work-tree=.",
                       "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "gc.auto=0",
                       "-c", "maintenance.auto=false", "-c", "submodule.recurse=false", "-c", "protocol.allow=never",
                       "-c", "credential.helper=", "-c", "commit.gpgsign=false", "-c", "core.attributesFile=/dev/null",
                       "-c", "core.excludesFile=/dev/null", "-c", "core.bigFileThreshold=1m"]
        let child = try ComponentProcess(program: program, arguments: options + arguments,
                                         directory: fd, timeout: timeout, gitSnapshot: true)
        defer { child.finish() }
        let result = try await child.receive(line: false, limit: limit)
        guard codes.contains(try await child.wait()) else { throw ComponentAdapterError.failed }
        try await check()
        return result
    }
}
