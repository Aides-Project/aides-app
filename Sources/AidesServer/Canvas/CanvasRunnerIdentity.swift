import CryptoKit
import Darwin
import Foundation
import Security

/// Never accept a helper path or an expected hash from a client, component,
/// environment variable or canvas. Both pins come from the signed app.
struct CanvasRunnerIdentity: Sendable {
    let path: String
    private let digest: String
    private let cdHash: String
    private let team: String?

    static let installed = CanvasRunnerIdentity()

    private init?() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = proc_pidpath(getpid(), &buffer, UInt32(buffer.count))
        guard count > 0 else { return nil }
        let server = URL(fileURLWithPath: String(decoding: buffer.prefix(Int(count)), as: UTF8.self))
        let helpers = server.deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard server.lastPathComponent == "AidesServer",
              helpers.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents",
              app.pathExtension == "app", Self.canonical(server.path),
              let envelope = Self.signature(app, envelope: true),
              let id = envelope[kSecCodeInfoIdentifier] as? String,
              ["org.typogalaxy.aides", "org.typogalaxy.aides.preview"].contains(id),
              let info = envelope[kSecCodeInfoPList] as? NSDictionary,
              let digest = info["AidesCanvasRunnerSHA256"] as? String, Self.hex(digest, length: 64),
              let cdHash = info["AidesCanvasRunnerCDHash"] as? String, Self.hex(cdHash, length: 40),
              let host = Self.signature(server),
              let hash = host[kSecCodeInfoUnique] as? Data,
              Self.running(getpid(), matches: Self.hexString(hash)),
              envelope[kSecCodeInfoTeamIdentifier] as? String == host[kSecCodeInfoTeamIdentifier] as? String
        else { return nil }
        self.path = helpers.appending(path: "AidesCanvasRunner").path
        self.digest = digest
        self.cdHash = cdHash
        self.team = host[kSecCodeInfoTeamIdentifier] as? String
    }

    private static func canonical(_ path: String) -> Bool {
        guard let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        return String(cString: resolved) == path
    }

    private static func hex(_ value: String, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func hexString(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func signature(_ url: URL, envelope: Bool = false) -> NSDictionary? {
        var code: SecStaticCode?, result: CFDictionary?
        // The app's signed Info.plist binds both helper pins. Checking unrelated
        // resources on every event would put the whole app on the critical path.
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | (envelope ? kSecCSDoNotValidateResources : 0))
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &result) == errSecSuccess
        else { return nil }
        return result as NSDictionary?
    }

    func verifyFile() throws {
        let url = URL(fileURLWithPath: path)
        var status = stat()
        guard Self.canonical(path),
              lstat(path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG
        else { throw CanvasRunnerError.unavailable }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw CanvasRunnerError.unavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard fstat(file.fileDescriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size > 0, status.st_size <= 32 << 20,
              let contents = try? file.read(upToCount: Int(status.st_size)), contents.count == status.st_size,
              Self.hexString(SHA256.hash(data: contents)) == digest,
              let signature = Self.signature(url),
              signature[kSecCodeInfoIdentifier] as? String == "org.typogalaxy.aides.canvas-runner",
              signature[kSecCodeInfoTeamIdentifier] as? String == team,
              signature[kSecCodeInfoEntitlementsDict] == nil,
              let hash = signature[kSecCodeInfoUnique] as? Data, Self.hexString(hash) == cdHash
        else { throw CanvasRunnerError.unavailable }
    }

    func verifySuspended(_ pid: pid_t) throws {
        guard Self.running(pid, matches: cdHash) else { throw CanvasRunnerError.unavailable }
    }

    private static func running(_ pid: pid_t, matches hash: String) -> Bool {
        var guest: SecCode?, requirement: SecRequirement?
        let attributes = [kSecGuestAttributePid: pid] as CFDictionary
        let expression = "cdhash H\"" + hash + "\""
        return SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess &&
            requirement != nil &&
            SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess &&
            guest.map { SecCodeCheckValidity($0, [], requirement) == errSecSuccess } == true
    }
}
