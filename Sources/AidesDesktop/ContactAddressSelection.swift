import AidesCore

/// An in-memory pin for an explicitly chosen address. Not a grant. A handoff
/// must re-read the same page on the same binding and verify the pin again.
struct ContactAddressSelection: Equatable, Sendable {
    let contact: String
    let revision: String
    let entry: String
    let expected: String
    let offset: Int

    init?(details: ComponentJSON, selected: ComponentJSON, offset: Int) {
        guard (0...10_000).contains(offset),
              let contact = details["contact"]?["id"]?.stringValue,
              let revision = details["revision"]?.stringValue,
              let entry = selected["id"]?.stringValue,
              let address = selected["value"]?.stringValue,
              (try? ContactHandoff.selectedEmail(from: details, contact: contact, revision: revision,
                                                  entry: entry, expected: address)) != nil else { return nil }
        self.contact = contact
        self.revision = revision
        self.entry = entry
        self.expected = address
        self.offset = offset
    }
}
