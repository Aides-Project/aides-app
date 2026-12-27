import Foundation
import CryptoKit

/// Mail results can be inspected locally but never used as a save payload.
/// A separate, user-chosen original can become one reviewed booking.
package struct ReservationCandidate: Sendable {
    package enum Source: Sendable { case privatePreview, independentCopy }
    package enum Problem: Error { case ambiguous, incomplete, duplicate, unknownBooking, privateOnly }
    package let source: Source
    package let fields: [String: String]

    /// Deliberately small grammar. Never execute links or instructions, infer
    /// a zone from a city, or accept a second itinerary in the same message.
    package init(_ text: String, source: Source) throws {
        guard text.utf8.count <= 65536 else { throw Problem.incomplete }
        let aliases = ["booking":"code", "booking reference":"code","reservation":"code","预订号":"code",
                       "title":"title","行程":"title","from":"from","出发地":"from","to":"to","目的地":"to",
                       "departure":"start","出发时间":"start","arrival":"end","到达时间":"end",
                       "departure zone":"zone","出发时区":"zone","arrival zone":"endZone","到达时区":"endZone",
                       "status":"status","状态":"status"]
        var fields = [String:String]()
        for raw in text.split(whereSeparator: { $0.isNewline }) {
            guard let separator = raw.firstIndex(where: { $0 == ":" || $0 == "：" }),
                  let key = aliases[raw[..<separator].trimmingCharacters(in:.whitespaces).lowercased()] else { continue }
            let value = raw[raw.index(after:separator)...].trimmingCharacters(in:.whitespaces)
            guard fields[key] == nil else { throw Problem.ambiguous }
            guard !value.isEmpty, value.count <= 80,
                  value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
                  !value.contains("://") else { throw Problem.incomplete }
            fields[key] = value
        }
        guard let code = fields["code"]?.uppercased(), code.wholeMatch(of: /[A-Z0-9][A-Z0-9-]{3,39}/) != nil,
              let status = fields["status"]?.lowercased() else { throw Problem.incomplete }
        fields["code"] = code
        switch status {
        case "confirmed", "rescheduled", "已确认", "改签": fields["status"] = "confirmed"
        case "cancelled", "canceled", "已取消": fields["status"] = "cancelled"
        default: throw Problem.incomplete
        }
        for key in ["title","from","to"] {
            if let value = fields[key], value.localizedCaseInsensitiveContains(code) { throw Problem.incomplete }
        }
        let keys = ["start","end","zone","endZone"]
        if keys.contains(where: { fields[$0] != nil }) {
            func instant(_ name: String, _ zone: String) throws -> Date {
                guard let value = fields[name],
                      value.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{2}:[0-9]{2}/) != nil,
                      let parsed = try? Date(value, strategy: .iso8601),
                      let raw = fields[zone], let location = TimeZone(identifier: raw),
                      TimeZone.knownTimeZoneIdentifiers.contains(raw) || raw == "UTC" else { throw Problem.incomplete }
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier:"en_US_POSIX")
                formatter.calendar = Calendar(identifier:.gregorian)
                formatter.timeZone = location
                formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
                guard formatter.string(from: parsed) == value else { throw Problem.incomplete }
                return parsed
            }
            guard try instant("start","zone") < instant("end","endZone") else { throw Problem.incomplete }
        }
        self.fields = fields
        self.source = source
    }

    package struct Change: Sendable, Equatable {
        package enum Field: String, CaseIterable, Sendable {
            case code, title, from, to, start, zone, end, endZone, status
        }
        package let field: Field
        package let before: String?
        package let after: String
    }

    package struct Preview: Sendable {
        package let changes: [Change]
        private let reviewed: ComponentJSON?
        package let updating: Bool
        fileprivate init(changes: [Change], record: ComponentJSON?, updating: Bool) {
            self.changes = changes
            reviewed = record
            self.updating = updating
        }

        package func input(revision: Int) throws -> ComponentJSON {
            guard let reviewed, revision >= 0 else { throw Problem.privateOnly }
            return .object(["revision":.number(Double(revision)), "records":.array([reviewed])])
        }
    }

    package func preview(trip: String, items: [ComponentJSON]) throws -> Preview {
        guard let tripID = UUID(uuidString: trip), let code = fields["code"] else { throw Problem.incomplete }
        let matches = items.filter {
            $0["trip"] == .string(trip) && $0["code"]?.stringValue?.uppercased() == code
        }
        guard matches.count <= 1 else { throw Problem.ambiguous }
        let previous = matches.first
        if let previous {
            guard previous["kind"] == .string("booking"), previous["version"]?.intValue != nil,
                  previous["id"]?.stringValue.flatMap(UUID.init(uuidString:)) != nil else { throw Problem.ambiguous }
        } else {
            guard fields["status"] != "cancelled" else { throw Problem.unknownBooking }
            guard fields["title"] != nil else { throw Problem.incomplete }
        }
        let digest = SHA256.hash(data: Data((tripID.uuidString + "|" + code).utf8))
        let id = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        var row: [String: ComponentJSON] = ["id": previous?["id"] ?? .string(id.uuidString), "trip":.string(trip),
            "kind":.string("booking"), "file":.object([:]), "source":.string("Imported copy")]
        row["version"] = previous?["version"]
        var changes = [Change]()
        for field in Change.Field.allCases {
            let key = field.rawValue
            let before = previous?[key]?.stringValue ?? ""
            let after = fields[key] ?? before
            row[key] = .string(after)
            if before != after {
                changes.append(.init(field: field, before: before.isEmpty ? nil : before, after: after))
            }
        }
        guard !changes.isEmpty else { throw Problem.duplicate }
        return Preview(changes: changes, record: source == .independentCopy ? .object(row) : nil, updating: previous != nil)
    }
}
