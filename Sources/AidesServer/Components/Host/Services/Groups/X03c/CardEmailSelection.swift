import AidesCore
import Foundation

/// Keep digests, not an address book. Indexes are one-based, and even a
/// canonically equivalent change to a label must invalidate the selection.
struct CardEmailSelection: Sendable {
    private let rows: [String]

    init(result: CJ) throws {
        guard let items = result["items"]?.arrayValue, (1...64).contains(items.count) else {
            throw ComponentAdapterError.denied
        }
        rows = try items.enumerated().map { offset, item in
            guard item.objectValue?.count == 3, item["index"] == .int(offset + 1),
                  item["label"]?.stringValue != nil, item["value"]?.stringValue != nil else {
                throw ComponentAdapterError.denied
            }
            return try TaskBasis.fingerprint(item)
        }
    }

    func check(_ claim: CJ) throws -> String {
        guard let index = claim["index"]?.intValue, (1...rows.count).contains(index),
              let label = claim["label"]?.stringValue, let address = claim["value"]?.stringValue else {
            throw ComponentAdapterError.denied
        }
        try CardDocument.check(label, max: 256)
        let item = CJ.object(["index": .int(index), "label": .string(label), "value": .string(address)])
        guard try TaskBasis.fingerprint(item) == rows[index - 1] else { throw ComponentAdapterError.conflict }
        return try MailCompose.address(address)
    }

    /// No replacement, reply, sender, other recipient or attachment may
    /// travel with this one explicitly selected address.
    static func checkDraft(_ input: CJ, recipient: String) throws {
        let keys = MailCompose.keys.union(["local", "revision"])
        guard let fields = input.objectValue, Set(fields.keys) == keys,
              keys.subtracting(["to", "subject", "body"]).allSatisfy({ fields[$0] == .string("") }),
              let address = fields["to"]?.stringValue, try MailCompose.address(address) == address,
              try TaskBasis.fingerprint(address) == recipient else { throw ComponentAdapterError.denied }
        _ = try MailCompose(input, local: true)
    }
}
