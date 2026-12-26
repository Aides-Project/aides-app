import AidesCore
import Foundation
import Network

/// Matches a host protocol, not a package name or account label. The host
/// independently checks the account, network peer, resource and operation.
enum ComponentStorageProfile: String, CaseIterable {
    case onedrive, webdav, googledrive, dropbox

    var title: String {
        switch self {
        case .onedrive: "OneDrive"
        case .dropbox: "Dropbox"
        case .webdav: "WebDAV"
        case .googledrive: "Google Drive"
        }
    }

    var origin: String {
        switch self {
        case .onedrive: "https://graph.microsoft.com"
        case .webdav: "https://webdav.invalid"
        case .dropbox: "https://api.dropboxapi.com"
        case .googledrive: GoogleDrivePurpose.view.origin
        }
    }

    var method: String { self == .webdav ? "appPassword" : "oauth" }
    var required: String { permissions[0] }

    /// Google Drive and Dropbox use dedicated reviewed OAuth profiles. Only
    /// resource binding uses the storage editor, never manual credentials.
    static func connector(entry: String, choices: [ComponentJSON]) -> Self? {
        guard entry != Self.googledrive.rawValue, entry != Self.dropbox.rawValue else { return nil }
        return binding(entry:entry, choices:choices)
    }

    static func binding(entry: String, choices: [ComponentJSON]) -> Self? {
        guard let profile = Self(rawValue: entry), choices.count == 1, choices[0].fieldID == entry,
              choices[0].text("origin") == profile.origin else { return nil }
        return profile
    }

    static func account(_ row: ComponentJSON) -> Self? {
        guard let profile = Self(rawValue: row.text("declaration")),
              row.text("entry") == profile.rawValue, row.text("origin") == profile.origin,
              row.text("method") == profile.method else { return nil }
        return profile
    }

    var permissions: [String] {
        switch self {
        case .googledrive: GoogleDrivePurpose.view.required.sorted() + GoogleDrivePurpose.view.options
        case .onedrive: ["drive.read","drive.download","drive.write","drive.upload","drive.sync","drive.agent"]
        case .webdav: ManualConnectionPolicy.webDAV
        case .dropbox: ["account_info.read","files.metadata.read","files.content.read","files.content.write"]
        }
    }

    func prerequisites(_ scope: String) -> Set<String> {
        switch scope {
        case "drive.export": ["drive.read"]
        case "drive.upload": ["drive.write"]
        case "dav.replace": ["dav.read"]
        case "dav.local", "dav.cloud": ["dav.agent"]
        default: []
        }
    }

    func allows(_ scopes: [String]) -> Bool {
        let selected = Set(scopes)
        if self == .dropbox && !selected.contains("files.metadata.read") { return false }
        if self == .googledrive { return selected.count == scopes.count && GoogleDrivePurpose.view.permits(selected) }
        if self == .webdav { return selected.count == scopes.count && ManualConnectionPolicy.permitsWebDAV(selected) }
        return selected.count == scopes.count && selected.contains(required) &&
            selected.isSubset(of: permissions) && selected.allSatisfy { prerequisites($0).isSubset(of: selected) }
    }

    func accepts(_ draft: ComponentAccountDraft) -> Bool {
        guard draft.method == method, allows(draft.scopes) else { return false }
        let subject = draft.subject.trimmed
        switch self {
        case .googledrive, .dropbox: return false
        case .onedrive:
            let ids = subject.components(separatedBy: ":")
            return ids.count == 2 && UUID(uuidString: ids[0])?.uuidString.lowercased() == ids[0] &&
                ids[1].wholeMatch(of: /[A-Za-z0-9-]{1,128}/) != nil
        case .webdav:
            return !subject.isEmpty && subject.utf8.count <= 512 && !subject.contains(":") &&
                subject.rangeOfCharacter(from: .controlCharacters) == nil &&
                Self.validDAVRoot(draft.endpoint.trimmed, privateNetwork: draft.privateNetwork)
        }
    }

    /// Local shape checks only. Never probe a typed URL or silently rewrite
    /// its authority or directory. The host checks DNS and TLS on use.
    static func validDAVRoot(_ text: String, privateNetwork: Bool) -> Bool {
        guard text.utf8.count <= 2048, !text.contains("\\"),
              let parts = URLComponents(string: text, encodingInvalidCharacters: false),
              parts.scheme == "https", let host = parts.host, !host.contains("%"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 443), !parts.percentEncodedPath.contains("//"),
              "https://" + host + (parts.port.map { ":" + String($0) } ?? "") + parts.percentEncodedPath == text
        else { return false }
        for part in parts.percentEncodedPath.split(separator: "/") {
            guard let name = part.removingPercentEncoding, name != ".", name != "..",
                  name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\;").union(.controlCharacters)) == nil,
                  name.range(of: "%[0-9a-fA-F]{2}", options: .regularExpression) == nil,
                  !name.unicodeScalars.contains(where: { $0.properties.isBidiControl || $0.properties.isDefaultIgnorableCodePoint }) else { return false }
        }
        if let permitted = ManualNetworkTarget.permitsLiteral(host, privateNetwork:privateNetwork) { return permitted }
        let labels = host.components(separatedBy: ".")
        return host.utf8.count <= 253 && host.lowercased() != "webdav.invalid" &&
            !host.lowercased().hasSuffix(".localhost") && labels.count > 1 &&
            labels.last?.contains(where: \.isLetter) == true && labels.allSatisfy {
                (1...63).contains($0.count) && $0.first != "-" && $0.last != "-" &&
                    $0.wholeMatch(of: /[a-zA-Z0-9-]+/) != nil
            }
    }
}

/// No DNS lookups from the UI. A hostname is checked on the host when
/// connecting, while a numeric address can be checked before typing a secret.
enum ManualNetworkTarget {
    static func permitsLiteral(_ host: String, privateNetwork: Bool) -> Bool? {
        if let ip = IPv4Address(host) {
            let address = ip.rawValue.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            return ServiceAddressPolicy.permitsIPv4(address, privateNetwork: privateNetwork)
        }
        if host.hasPrefix("["), host.hasSuffix("]"), let ip = IPv6Address(String(host.dropFirst().dropLast())) {
            return ServiceAddressPolicy.permitsIPv6(Array(ip.rawValue), privateNetwork: privateNetwork)
        }
        return nil
    }
}
