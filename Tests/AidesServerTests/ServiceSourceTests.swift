import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ServiceSourceTests {
    @Test func fixedOriginsAndIsolatedSubjects() throws {
        let entries = ["zotero","readwise","reader","openalex","pubmed","usda","aeroapi","tmdb",
                       "toggl","googlebooks","youtubepublic","paperless","immich","wordpress","homeassistant"]
        for id in entries {
            let source = try #require(ComponentServiceSource.source(id))
            #expect(ComponentServiceSource.reserves(source.origin.uppercased() + ".:443/path"))
            #expect(!ComponentServiceSource.reserves(source.origin + ".example.org"))
            #expect(!ComponentOAuthService.required(entry:id, declaration:id, origin:source.origin))
            #expect(source.bound == ["wordpress","homeassistant","paperless","immich"].contains(id))
        }
        #expect(ComponentServiceSource.source("ZOTERO") == nil)
        #expect(!ComponentServiceSource.reserves("https://www.googleapis.com"))
        let source = try #require(ComponentServiceSource.source("zotero"))
        #expect(source.validSubject("123"))
        for invalid in ["0001","-1","9\n","account@example.org","9999999999999999999"] {
            #expect(!source.validSubject(invalid))
        }
        let key = try #require(ComponentServiceSource.source("immich"))
        #expect(key.validSubject(UUID().uuidString))
        #expect(!key.validSubject("user@example.org"))
    }

    @Test func credentialFormats() {
        func permits(_ entry: String, _ subject: String, _ value: String) -> Bool {
            ManualConnectionPolicy.validSecret(value, declaration: entry, subject: subject)
        }
        #expect(!permits("homeassistant","oauth","example"))
        #expect(!permits("wordpress","user:other","abcd abcd abcd abcd abcd abcd"))
        #expect(!permits("wordpress","user","password"))
        #expect(permits("wordpress","user","abcd abcd abcd abcd abcd abcd"))
        #expect(permits("wordpress","user","abcdabcdabcdabcdabcdabcd"))
        #expect(!permits("toggl","123","token:password"))
        #expect(permits("toggl","123","example"))
        #expect(!permits("paperless",UUID().uuidString,"test\r\nnext"))
        #expect(!permits("reader",UUID().uuidString,"Token demo"))
    }
}
