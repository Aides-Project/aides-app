import AidesCore
import Foundation

extension MetRequest {
    /// Only the canonical museum page may leave the adapter as a link.
    /// Even an open image requires a separate host read and rights review.
    func detail(_ raw: CJ, expected id: String) throws -> CJ {
        let page = "https://www.metmuseum.org/art/collection/search/" + id
        guard let actual = raw["objectID"]?.intValue, String(actual) == id,
              raw["objectURL"] == .string(page) else { throw ComponentAdapterError.invalid }
        var record: [String: CJ] = ["objectID": .string(id), "objectURL": .string(page)]
        var fields = ["accessionNumber": 256, "title": 512, "artistDisplayName": 1024, "objectDate": 512,
                      "medium": 1024, "creditLine": 1024]
        if !agent {
            fields["department"] = 256
            fields["dimensions"] = 2048
            fields["culture"] = 512
            fields["rightsAndReproduction"] = 2048
        }
        for (field, maximum) in fields {
            guard let value = raw[field]?.stringValue, value.utf8.count <= 65_536, !value.contains("://"),
                  !value.localizedCaseInsensitiveContains("images.metmuseum.org") else {
                record[field] = .string("")
                continue
            }
            let text = value.components(separatedBy: .controlCharacters.union(.newlines))
                .filter { !$0.isEmpty }.joined(separator: " ")
            // Cap UTF-8 bytes too, even if one grapheme contains many combining marks.
            if text.utf8.count > maximum {
                var prefix = ""
                for character in text {
                    guard prefix.utf8.count + character.utf8.count <= maximum - 3 else { break }
                    prefix.append(character)
                }
                record[field] = .string(prefix + "…")
            } else {
                record[field] = .string(text)
            }
        }
        let rights = MetRights.evaluate(raw, objectID: id)
        record["metadataDate"] = .string(MetRights.revision(raw) ?? "")
        record["openImage"] = .bool(rights.openImage)
        record["citation"] = .string(rights.citation)
        return .object(record)
    }
}
