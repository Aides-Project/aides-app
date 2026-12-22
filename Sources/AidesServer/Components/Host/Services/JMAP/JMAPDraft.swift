import AidesCore
import Foundation

extension JMAPClient {
    /// Draft creation does not accept raw header fields, MIME trees, arbitrary
    /// body references, or an envelope. Submission references a saved Email.
    func validateDraft(_ email: [String:CJ]) throws {
        let fields: Set<String> = ["mailboxIds","keywords","from","to","cc","bcc","replyTo","subject",
                                   "textBody","bodyValues","inReplyTo","references","attachments"]
        guard fields.isSuperset(of: email.keys), Self.mailboxes(email["mailboxIds"]),
              email["mailboxIds"]?.objectValue?.count == 1,
              let flags = email["keywords"]?.objectValue, flags["$draft"] == .bool(true),
              flags.allSatisfy({ ["$draft","$seen"].contains($0.key) && $0.value == .bool(true) }),
              Self.header(email["subject"], bytes: 998), email["from"]?.arrayValue?.count == 1,
              let bodies = email["textBody"]?.arrayValue, bodies.count == 1,
              let part = bodies.first?["partId"]?.stringValue, JMAPSession.validID(part),
              bodies.first == .object(["type":.string("text/plain"),"partId":.string(part)]),
              let text = email["bodyValues"]?[part]?["value"]?.stringValue,
              email["bodyValues"] == .object([part:.object(["value":.string(text)])]),
              !text.contains("\0"), text.utf8.count <= 524288 else { throw ComponentAdapterError.invalid }
        for field in ["from","to","cc","bcc","replyTo"] where email[field] != nil {
            guard let addresses = email[field]?.arrayValue, addresses.count <= 100 else { throw ComponentAdapterError.invalid }
            for item in addresses {
                guard let address = item.objectValue, Set(address.keys).isSubset(of: ["name","email"]),
                      let value = address["email"]?.stringValue, Self.header(.string(value), bytes: 254),
                      value.components(separatedBy: "@").count == 2, !value.hasPrefix("@"), !value.hasSuffix("@"),
                      value.rangeOfCharacter(from: CharacterSet(charactersIn: "<>,;").union(.whitespacesAndNewlines)) == nil,
                      address["name"] == nil || address["name"] == .null || Self.header(address["name"], bytes: 256)
                else { throw ComponentAdapterError.invalid }
            }
        }
        for key in ["inReplyTo","references"] where email[key] != nil {
            guard let ids = email[key]?.arrayValue, ids.count <= 100,
                  ids.allSatisfy({ Self.header($0, bytes: 998) && $0.stringValue?.contains("@") == true })
            else { throw ComponentAdapterError.invalid }
        }
        if let value = email["attachments"] {
            guard let files = value.arrayValue, files.count <= 32, files.isEmpty || scopes.contains("mail.attachment")
            else { throw ComponentAdapterError.denied }
            for item in files {
                guard let file = item.objectValue, Set(file.keys).isSubset(of: ["blobId","name","type","disposition"]),
                      let id = file["blobId"]?.stringValue, JMAPSession.validID(id),
                      let name = file["name"]?.stringValue, Self.header(.string(name), bytes: 255),
                      !["", ".", ".."].contains(name), !name.contains("/"), !name.contains("\\"),
                      let type = file["type"]?.stringValue, type.utf8.count <= 127,
                      type.wholeMatch(of: /[a-zA-Z0-9.+_-]+\/[a-zA-Z0-9.+_-]+/) != nil,
                      file["disposition"] == nil || file["disposition"] == .string("attachment")
                else { throw ComponentAdapterError.invalid }
            }
        }
    }

    private static func header(_ value: CJ?, bytes: Int) -> Bool {
        guard let text = value?.stringValue else { return false }
        return text.utf8.count <= bytes && text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}
