import AidesCore
import Darwin
import Foundation
import Security

/// Only a sibling from the same application package can receive the private
/// envelope. The host can never choose a program, argv, environment or cwd.
enum RemoteProjectEditHelper {
    typealias Permit = @MainActor @Sendable (UUID, UUID, String) async throws -> RemoteEditReply

    private struct Program {
        let executable: URL
        let digest: Data?
    }

    // Validate the app seal once, then pin the live helper on each launch.
    // In particular, do not write a bookmark-derived path to an executable
    // swapped into Helpers after verification.
    private static let program: Program? = {
        guard let binary = Bundle.main.executableURL else { return nil }
        let location = binary.resolvingSymlinksInPath().deletingLastPathComponent()
        let helpers: URL
        if location.lastPathComponent == "MacOS" {
            helpers = location.deletingLastPathComponent().appending(component: "Helpers")
        } else {
            #if DEBUG
            guard binary.lastPathComponent == "AidesDesktop" else { return nil }
            helpers = location
            #else
            return nil
            #endif
        }
        let program = helpers.appending(component: "AidesServer")
        var info = stat()
        guard program.resolvingSymlinksInPath().path == program.path,
              lstat(program.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o022 == 0, FileManager.default.isExecutableFile(atPath: program.path)
        else { return nil }
        #if DEBUG
        if location.lastPathComponent != "MacOS" { return Program(executable: program, digest: nil) }
        #endif
        var helper: SecStaticCode?, desktop: SecCode?, bundle: SecStaticCode?, details: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(program as CFURL, [], &helper) == errSecSuccess, let helper,
              SecCodeCopySigningInformation(helper, [], &details) == errSecSuccess,
              let hash = (details as NSDictionary?)?[kSecCodeInfoUnique] as? Data, !hash.isEmpty,
              SecCodeCopySelf([], &desktop) == errSecSuccess, let desktop,
              SecCodeCopyStaticCode(desktop, [], &bundle) == errSecSuccess, let bundle,
              SecStaticCodeCheckValidity(bundle, flags, nil) == errSecSuccess else { return nil }
        return Program(executable: program, digest: hash)
    }()

    @concurrent static func available() async -> Bool { program != nil }

    private static func verify(_ process: Process, against hash: Data) throws {
        var code: SecCode?, rule: SecRequirement?
        let attributes = [kSecGuestAttributePid: process.processIdentifier] as CFDictionary
        let pin = "cdhash H\"" + hash.map { String(format: "%02x", $0) }.joined() + "\""
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(pin as CFString, [], &rule) == errSecSuccess, let rule,
              SecCodeCheckValidity(code, [], rule) == errSecSuccess else { throw ServerError.invalidResponse }
    }

    /// Keep the pipe nonblocking. A slow or crashed worker cannot freeze
    /// the UI, hold a write authorization open, or signal the app on EPIPE.
    @concurrent static func run(_ request: RemoteEditDiskRequest, permit: @escaping Permit) async throws -> Data {
        try Task.checkCancellation()
        guard let program else { throw ServerError.invalidResponse }
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = program.executable
        child.arguments = ["project-edit-device"]
        child.currentDirectoryURL = URL(filePath: "/")
        child.environment = ["LC_ALL": "C"]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting.fileDescriptor, reader = output.fileHandleForReading.fileDescriptor
        guard fcntl(writer, F_SETFL, O_NONBLOCK) == 0, fcntl(writer, F_SETNOSIGPIPE, 1) == 0,
              fcntl(reader, F_SETFL, O_NONBLOCK) == 0 else { throw ServerError.invalidResponse }
        let deadline = ContinuousClock.now + .seconds(85)
        try child.run()
        defer {
            try? input.fileHandleForWriting.close()
            if child.isRunning { child.terminate() }
        }

        if let digest = program.digest { try verify(child, against: digest) }
        try await write(request, to: writer, before: deadline)
        var line = Data(), buffer = [UInt8](repeating: 0, count: 64 << 10)
        var result: Data?
        while true {
            try check(deadline)
            let count = Darwin.read(reader, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                guard errno == EAGAIN || errno == EINTR else { throw ServerError.invalidResponse }
                try await Task.sleep(for: .milliseconds(4))
                continue
            }
            guard result == nil, line.count + count <= RemoteEditDiskEvent.lineLimit + 1 else {
                throw ServerError.invalidResponse
            }
            let chunk = buffer.prefix(count)
            line.append(contentsOf: chunk)
            // Each event is either terminal or requires a reply before the next byte.
            guard let end = chunk.firstIndex(of: 10) else { continue }
            guard end == count - 1 else { throw ServerError.invalidResponse }
            line.removeLast()
            let event = try AppJSON.decoder().decode(RemoteEditDiskEvent.self, from: line)
            line.removeAll()
            switch event {
            case .failed: throw ServerError.invalidResponse
            case let .result(data):
                guard !data.isEmpty, data.count <= RemoteEditTransfer.limit else { throw ServerError.invalidResponse }
                result = data
            case let .permit(job, item, seal):
                let expires = min(deadline, .now + .seconds(2))
                let reply = try await permit(job, item, seal)
                guard reply == .authorized(job, item, seal) else { throw ServerError.invalidResponse }
                try await write(reply, to: writer, before: expires)
            }
        }
        while child.isRunning {
            try check(deadline)
            try await Task.sleep(for: .milliseconds(4))
        }
        guard child.terminationStatus == 0, let result, line.isEmpty else { throw ServerError.invalidResponse }
        return result
    }

    private static func check(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard .now < deadline else { throw ServerError.invalidResponse }
    }

    private static func write<T: Encodable>(_ value: T, to fd: Int32, before deadline: ContinuousClock.Instant) async throws {
        var data = try AppJSON.encoder().encode(value)
        guard data.count <= RemoteEditDiskEvent.lineLimit else { throw ServerError.invalidResponse }
        data.append(10)
        var offset = 0
        while offset < data.count {
            try check(deadline)
            let count = data.withUnsafeBytes {
                Darwin.write(fd, $0.baseAddress?.advanced(by: offset), $0.count - offset)
            }
            if count > 0 { offset += count }
            else if count < 0 && (errno == EAGAIN || errno == EINTR) { try await Task.sleep(for: .milliseconds(4)) }
            else { throw ServerError.invalidResponse }
        }
    }
}
