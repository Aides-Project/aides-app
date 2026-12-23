import AidesCore
import AppKit
import Security

/// Resolve a document's default handler, then pin the exact inspected system
/// application. Do not let Launch Services reinterpret the file as a program.
struct DevicePresentationApp: Sendable {
    let url: URL
    let identifier: String
    static let grapher = "com.apple.grapher"

    static func checked(_ candidate: URL?, format: DevicePresentationFormat, discovery: Bool = false) throws -> Self {
        guard let candidate, candidate.isFileURL else { throw AppleFailure.unavailable }
        let url = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let identifier = switch format {
        case .text: "com.apple.TextEdit"
        case .pdf, .png, .jpeg: "com.apple.Preview"
        case .grapher: grapher
        }
        guard url.path.hasPrefix("/System/Applications/") else { throw AppleFailure.unsupported }
        let rule = try AutomationApplication.requirement("identifier \"\(identifier)\" and anchor apple")
        let flags = discovery ? SecCSFlags(rawValue: kSecCSBasicValidateOnly) : []
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess else { throw AppleFailure.unauthorized }
        return .init(url: url, identifier: identifier)
    }

    @concurrent static func hasGrapher() async -> Bool {
        let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: grapher)
        return (try? checked(app, format: .grapher, discovery: true)) != nil
    }

    @concurrent static func resolve(_ file: URL, format: DevicePresentationFormat) async throws -> Self {
        let workspace = NSWorkspace.shared
        let app = try DeviceFileSnapshot.withoutHydration {
            format == .grapher ? workspace.urlForApplication(withBundleIdentifier: grapher) :
                workspace.urlForApplication(toOpen: file)
        }
        return try checked(app, format: format)
    }

    @MainActor func open(_ file: URL) async throws {
        let options = NSWorkspace.OpenConfiguration()
        options.addsToRecentItems = false
        options.activates = true
        options.promptsUserIfNeeded = false
        // The OS may have received this request even if the caller loses the
        // connection. Never fall back to a second application or retry.
        do {
            let running = try await NSWorkspace.shared.open([file], withApplicationAt: url, configuration: options)
            guard !running.isTerminated, running.bundleIdentifier == identifier,
                  running.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == url else {
                throw AppleFailure.unknown
            }
        } catch { throw AppleFailure.unknown }
    }
}
