import Foundation

/// RFC 6638. A shared calendar can be readable (even writable) without
/// belonging to the authenticated principal. Never infer a sender from the
/// login name, a local address book, or an event's own ORGANIZER field.
enum DAVSchedule {
    static func addresses(in site: ServiceInstance, scope: DAVScope, path: [String], selector: String?,
                          options: @Sendable () async throws -> ServiceResponse,
                          fetch: @Sendable ([String]) async throws -> ServiceResponse) async throws -> Set<String> {
        guard scope.profile == "caldav", let selector, let name = path.last,
              name.utf8.elementsEqual(selector.utf8) else { throw ComponentAdapterError.denied }
        try scope.check(path, collection: true)
        let capabilities = try await options()
        guard [200, 204].contains(capabilities.status), let dav = capabilities.headers["dav"],
              supportsScheduling(dav) else { return [] }

        // Only query host-generated URLs. A failed capability/property check
        // keeps the invitation read-only. Cancellation and transport failures
        // propagate, including revocation detected during a request.
        func read(_ target: [String]) async throws -> DAVRow? {
            let result = try await fetch(target)
            guard result.status == 207,
                  let page = try? DAVPage.parse(response: result, endpoint: site.endpoint, path: target, depth: 0),
                  let row = page.rows.first, row.status == nil, row.failures.isEmpty else { return nil }
            return row
        }
        let principal = DAVRead.root + ["principals", "users", scope.uid]
        guard let collection = try await read(path),
              collection.properties["resourcetype"] == "calendar", collection.canRead,
              try site.matchesDAV(collection.properties["current-user-principal"], path: principal),
              try site.matchesDAV(collection.properties["owner"], path: principal),
              let account = try await read(principal),
              try site.matchesDAV(account.properties["calendar-home-set"], path: scope.home),
              let hrefs = account.calendarUserHrefs else { return [] }

        var mail = Set<String>()
        for href in hrefs {
            if href.prefix(7).lowercased() == "mailto:" {
                guard let address = mailbox(href.dropFirst(7)) else { return [] }
                mail.insert(address)
            } else if href.hasPrefix("urn:uuid:"), UUID(uuidString: String(href.dropFirst(9))) != nil {
                continue
            } else if try !site.matchesDAV(href, path: principal) {
                return []
            }
        }
        return mail
    }

    private static func supportsScheduling(_ header: String) -> Bool {
        // Require the complete compliance token. Do not accept a prefix, an
        // arbitrary URI, or a comma embedded in an extension identifier.
        let classes = header.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return classes.contains("calendar-auto-schedule") && classes.allSatisfy {
            $0.wholeMatch(of: /[A-Za-z0-9._-]+|<[^<>,\s]+>/) != nil
        }
    }

    static func mailbox(_ text: Substring) -> String? {
        // Single unambiguous ASCII mailbox. No recipients list, query fields,
        // quoted local-part, or percent-decoding with alternate meanings.
        guard text.utf8.count <= 254, text.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.count <= 64,
              parts[0].wholeMatch(of: /[A-Za-z0-9_+'~-]+(?:\.[A-Za-z0-9_+'~-]+)*/) != nil else { return nil }
        let labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({
            $0.wholeMatch(of: /[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?/) != nil
        }) else { return nil }
        return text.lowercased()
    }
}
