import Foundation
import Testing
@testable import AidesCore

struct ProjectEditPathTests {
    @Test func segmentedNamesRetainDisplaySpellingAndLegacyBoundary() throws {
        let value = "reading/templates/周报.md"
        let path = try ProjectRelativePath(value)
        #expect(path.components == ["reading", "templates", "周报.md"])
        #expect(path.leaf == "周报.md")
        #expect(path.value == value)
        #expect(try ProjectRelativePath("A/CAFÉ.md").key == ProjectRelativePath("a/cafe\u{301}.md").key)
        #expect(try JSONDecoder().decode(ProjectRelativePath.self, from: JSONEncoder().encode(path)) == path)
        #expect(throws: (any Error).self) { try ComponentFilePin.validate(value) }
    }

    @Test func decodingCannotBypassLeafOrSegmentRestrictions() throws {
        for path in [
            "", "a/", "/a", "a//b", ".", "..", "a/./b", "a/../b", "../x", "a/../", "a\\b",
            "a/ b", "a:b", "a\u{0}/b", "a\u{202e}b", "a∕b", "a⁄b", "a＼b", "a／b", "a⧸b", "a∖b",
            "a/.git/config", "a/．git/config", "a/ChEcK.SH", "a/．env", "a/Credentials.json",
            "a/secret", "a/ID_ED25519", "a/token.json", "a/key.pem", "a/.aides-edit-recovery/b",
            "a/aides.sqlite3", "a/" + String(repeating: "b", count: 181),
            String(repeating: "a/", count: 32) + "b"
        ] {
            #expect(throws: (any Error).self) { try ProjectRelativePath(path) }
            #expect(throws: (any Error).self) {
                try JSONDecoder().decode(ProjectRelativePath.self, from: JSONEncoder().encode(path))
            }
        }
    }
}
