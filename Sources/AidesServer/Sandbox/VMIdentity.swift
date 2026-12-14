import Darwin
import Foundation
import Security

/// Compiled into both executables. Validate the two running images against
/// the same sealed app, including ad hoc builds that have no Team ID.
enum VMIdentity {
    static func helper(server: pid_t, guest: pid_t? = nil) -> URL? {
        #if arch(arm64)
        guard #available(macOS 26, *), let serverPath = processPath(server),
              serverPath.lastPathComponent == "AidesServer" else { return nil }
        let helpers = serverPath.deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        let helper = helpers.appending(path: "AidesLinuxVM")
        let resource = contents.appending(path: "Resources/LinuxVM")
        guard app.pathExtension == "app", helpers.lastPathComponent == "Helpers",
              contents.lastPathComponent == "Contents", canonical(serverPath),
              canonical(helper),
              guest == nil || guest.flatMap(processPath)?.path == helper.path,
              let bundle = Bundle(url: app), let id = bundle.bundleIdentifier,
              ["org.typogalaxy.aides", "org.typogalaxy.aides.preview"].contains(id),
              FileManager.default.isExecutableFile(atPath: helper.path),
              ["kernel", "init.tgz", "alpine.tgz"].allSatisfy({
                  let url = resource.appending(path: $0)
                  return canonical(url) && FileManager.default.isReadableFile(atPath: url.path)
              }),
              let envelope = signingInfo(app, nested: true), let host = signingInfo(serverPath),
              let vm = signingInfo(helper), running(server, matches: host),
              guest.map({ running($0, matches: vm) }) ?? true,
              sameTeam(envelope, host), sameTeam(host, vm),
              let grants = vm[kSecCodeInfoEntitlementsDict] as? [String: Any],
              grants["com.apple.security.virtualization"] as? Bool == true, grants.count == 1
        else { return nil }
        return helper
        #else
        return nil
        #endif
    }

    private static func canonical(_ path: URL) -> Bool {
        guard let absolute = realpath(path.path, nil) else { return false }
        defer { free(absolute) }
        return String(cString: absolute) == path.path
    }

    private static func processPath(_ pid: pid_t) -> URL? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let bytes = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard bytes > 0 else { return nil }
        return URL(fileURLWithPath: String(decoding: buffer.prefix(Int(bytes)), as: UTF8.self))
    }

    private static func signingInfo(_ url: URL, nested: Bool = false) -> NSDictionary? {
        var code: SecStaticCode?, result: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | (nested ? kSecCSCheckNestedCode : 0))
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &result) == errSecSuccess
        else { return nil }
        return result as NSDictionary?
    }

    private static func running(_ pid: pid_t, matches info: NSDictionary) -> Bool {
        let attributes = [kSecGuestAttributePid: pid] as CFDictionary
        var guest: SecCode?, resolved: SecStaticCode?, result: CFDictionary?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest,
              SecCodeCheckValidity(guest, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(guest, [], &resolved) == errSecSuccess, let resolved,
              SecCodeCopySigningInformation(resolved, [], &result) == errSecSuccess,
              let hash = (result as NSDictionary?)?[kSecCodeInfoUnique] as? Data
        else { return false }
        return hash == info[kSecCodeInfoUnique] as? Data
    }

    private static func sameTeam(_ lhs: NSDictionary, _ rhs: NSDictionary) -> Bool {
        lhs[kSecCodeInfoTeamIdentifier] as? String == rhs[kSecCodeInfoTeamIdentifier] as? String
    }
}
