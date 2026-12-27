import AidesCore
import Darwin
import Foundation
import Security

/// This mode exits after one framed request without constructing Host,
/// opening a workspace store or listening for network requests.
enum RemoteEditDiskPipe {
    static func run() {
        do {
            try validateParent()
            let request: RemoteEditDiskRequest = try receive(limit: RemoteEditDiskEvent.lineLimit,
                                                             until: .now + .seconds(15))
            try send(.result(RemoteEditDisk(request).perform()))
        } catch {
            // Neither stderr nor a failure frame may include paths or bytes.
            try? send(.failed)
        }
    }

    static func permit(job: UUID, item: UUID, fingerprint: String) throws -> ContinuousClock.Instant {
        let until = ContinuousClock.now + .seconds(2)
        try send(.permit(job, item, fingerprint))
        let reply: RemoteEditReply = try receive(limit: 1024, until: until)
        guard reply == .authorized(job, item, fingerprint), ContinuousClock.now < until,
              getppid() > 1 else { throw CancellationError() }
        return until
    }

    private static func send(_ event: RemoteEditDiskEvent) throws {
        var frame = try AppJSON.encoder().encode(event)
        guard frame.count <= RemoteEditDiskEvent.lineLimit else { throw ProjectIO.changed }
        frame.append(10)
        try FileHandle.standardOutput.write(contentsOf: frame)
    }

    /// Never buffer the next authorization. Only one request can be outstanding.
    private static func receive<T: Decodable>(limit: Int, until: ContinuousClock.Instant) throws -> T {
        var frame = Data()
        var bytes = [UInt8](repeating: 0, count: min(limit + 1, 65_536))
        var poller = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        while ContinuousClock.now < until {
            let available = poll(&poller, 1, 100)
            if available == 0 || (available < 0 && errno == EINTR) { continue }
            guard available > 0, poller.revents & Int16(POLLIN) != 0 else { throw CancellationError() }
            let count = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0, count + frame.count <= limit + 1 else { throw ProjectIO.changed }
            let block = bytes.prefix(count)
            if let end = block.firstIndex(of: 10) {
                guard end == count - 1 else { throw ProjectIO.changed }
                frame.append(contentsOf: block.dropLast())
                return try AppJSON.decoder().decode(T.self, from: frame)
            }
            frame.append(contentsOf: block)
        }
        throw CancellationError()
    }

    /// Never serve a socket, terminal or file as a desktop pipe. In an app
    /// bundle also require the actual running desktop image in that bundle.
    private static func validateParent() throws {
        var info = stat()
        for fd in [STDIN_FILENO, STDOUT_FILENO] {
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else { throw ProjectIO.changed }
        }
        func path(_ pid: pid_t) throws -> URL {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard count > 0 else { throw ProjectIO.changed }
            return URL(fileURLWithPath: String(decoding: buffer.prefix(Int(count)), as: UTF8.self))
        }
        let server = try path(getpid())
        let helpers = server.deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        #if DEBUG
        // SwiftPM development executables have no signed app envelope.
        if app.pathExtension != "app" && helpers.lastPathComponent != "Helpers" { return }
        #endif
        let parent = getppid()
        guard parent > 1, server.lastPathComponent == "AidesServer", helpers.lastPathComponent == "Helpers",
              contents.lastPathComponent == "Contents", app.pathExtension == "app",
              try path(parent).path == contents.appending(path: "MacOS/AidesDesktop").path,
              let bundle = Bundle(url: app), let id = bundle.bundleIdentifier,
              ["org.typogalaxy.aides", "org.typogalaxy.aides.preview"].contains(id)
        else { throw ProjectIO.changed }
        var desktop: SecCode?, signed: SecStaticCode?, details: CFDictionary?
        let attributes = [kSecGuestAttributePid: parent] as CFDictionary
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSDoNotValidateResources)
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &signed) == errSecSuccess, let signed,
              SecStaticCodeCheckValidity(signed, flags, nil) == errSecSuccess,
              SecCodeCopySigningInformation(signed, [], &details) == errSecSuccess,
              let hash = (details as NSDictionary?)?[kSecCodeInfoUnique] as? Data, !hash.isEmpty,
              SecCodeCopyGuestWithAttributes(nil, attributes, [], &desktop) == errSecSuccess, let desktop
        else { throw ProjectIO.changed }
        let pin = "cdhash H\"" + hash.map { String(format: "%02x", $0) }.joined() + "\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(pin as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(desktop, [], requirement) == errSecSuccess, getppid() == parent
        else { throw ProjectIO.changed }
    }
}
