import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupMetRightsTests {
    private let id = "45734"
    private let page = "https://www.metmuseum.org/art/collection/search/45734"
    private let small = "https://images.metmuseum.org/CRDImages/as/web-large/DP251139.jpg"
    private let original = "https://images.metmuseum.org/CRDImages/as/original/DP251139.jpg"

    private func object(_ changes: [String: CJ] = [:], omitting: [String] = []) -> CJ {
        var fields: [String: CJ] = [
            "objectID": .int(45734), "objectURL": .string(page), "metadataDate": .string("2026-02-28T04:58:01.027Z"),
            "title": .string("Quail and Millet"), "artistDisplayName": .string("Kiyohara Yukinobu"),
            "objectDate": .string("late 17th century"), "accessionNumber": .string("36.100.45"),
            "creditLine": .string("The Howard Mansfield Collection, Purchase, Rogers Fund, 1936"),
            "isPublicDomain": .bool(true), "rightsAndReproduction": .string(""),
            "primaryImageSmall": .string(small), "primaryImage": .string(original)
        ]
        fields.merge(changes) { _, new in new }
        for key in omitting { fields[key] = nil }
        return .object(fields)
    }

    @Test func creditAndRightsAreSpecificToOneObject() {
        let result = MetRights.evaluate(object(), objectID: id)
        #expect(result.openImage)
        for part in ["Quail and Millet", "Kiyohara Yukinobu", "late 17th century", "36.100.45",
                     "The Metropolitan Museum of Art, New York, The Howard Mansfield Collection, Purchase, Rogers Fund, 1936",
                     "At retrieval", "Open Access image (CC0)", page] {
            #expect(result.citation.contains(part))
        }
        #expect(!result.citation.contains("images.metmuseum.org"))
        for wrong in ["", "045734", "45735", "45734?"] {
            let rejected = MetRights.evaluate(object(), objectID: wrong)
            #expect(!rejected.openImage)
            #expect(!rejected.citation.contains("https:"))
        }
        #expect(!MetRights.evaluate(object(["objectURL": .string(page + "0")]), objectID: id).openImage)
    }

    @Test func searchFlagsAndIncompleteOrConflictingRecordsNeverAuthorizeImages() {
        for input in [
            object(["isPublicDomain": .bool(false), "hasImages": .bool(true)]),
            object(["isPublicDomain": .number(1)]), object(["isPublicDomain": .string("true")]),
            object(["rightsAndReproduction": .string("© Estate of the artist")]),
            object(["rightsAndReproduction": .null]), object(omitting: ["rightsAndReproduction"]),
            object(omitting: ["isPublicDomain"]), object(omitting: ["primaryImage", "primaryImageSmall"]),
            object(["primaryImage": .string(""), "primaryImageSmall": .string(""), "additionalImages": .array([.string(original)])])
        ] {
            let result = MetRights.evaluate(input, objectID: id)
            #expect(!result.openImage)
            #expect(result.citation.contains("Basic metadata (CC0)"))
            #expect(result.citation.contains("metadata only"))
            #expect(result.citation.hasSuffix(page))
            #expect(!result.citation.contains("Open Access image"))
        }
    }

    @Test func onlyExactPrimaryJPEGRoutesAreAllowed() {
        let directory = "https://images.metmuseum.org/CRDImages/as/web-large/"
        for url in [
            small.replacingOccurrences(of: "https:", with: "http:"),
            small.replacingOccurrences(of: ".org/", with: ".org.example/"),
            small.replacingOccurrences(of: ".org/", with: ".org:443/"),
            small.replacingOccurrences(of: ".org/", with: ".org@another.example/"),
            small + "#fragment", small + "?extra", small + "\n", original,
            directory + "../name.jpg", directory + "%2e%2e/file.jpg", directory + "a%2Fb.jpg",
            directory + "img.svg", directory + "x.jpg.exe", directory + "x.jpg%00.jpg",
            directory + String(repeating: "x", count: 512) + ".jpg"
        ] {
            #expect(!MetRights.evaluate(object(["primaryImageSmall": .string(url)]), objectID: id).openImage)
        }
        #expect(MetRights.evaluate(object(omitting: ["primaryImageSmall"]), objectID: id).openImage)
        #expect(MetRights.evaluate(object(["primaryImageSmall": .string(directory + "DP%201.JPG")]), objectID: id).openImage)
    }

    @Test func citationIsOneBoundedLineWithNoImageURLs() {
        let long = String(repeating: "夜🌆", count: 700)
        let fields = ["title", "artistDisplayName", "objectDate", "medium", "creditLine", "accessionNumber"]
        let input = object(Dictionary(uniqueKeysWithValues: fields.map { ($0, CJ.string("甲\n\t\u{202E}乙" + long)) }))
        let result = MetRights.evaluate(input, objectID: id)
        #expect(result.citation.utf8.count <= 2048)
        #expect(result.citation.hasPrefix("甲 乙"))
        #expect(!result.citation.contains("\n"))
        #expect(result.citation.hasSuffix(page))
        let injection = object(["title": .string(small), "creditLine": .string("credit " + original)])
        #expect(!MetRights.evaluate(injection, objectID: id).citation.contains("images.metmuseum.org"))
    }

    @Test func previewsRequireFreshRightsVersionAndMatchingAttribution() throws {
        let preview = try #require(MetRights.preview(object(), objectID: id))
        #expect(preview.url.absoluteString == small)
        #expect(preview.objectID == id)
        #expect(preview.revision == "2026-02-28T04:58:01.027Z")
        #expect(preview.citation == MetRights.evaluate(object(), objectID: id).citation)
        #expect(preview.revalidated(with: object()))
        for update in [
            CJ.null, object(["isPublicDomain": .bool(false)]),
            object(["rightsAndReproduction": .string("Restricted")]),
            object(["metadataDate": .string("2026-03-01T00:00:00Z")]),
            object(["objectID": .int(45735), "objectURL": .string(page + "1")]),
            object(["primaryImageSmall": .string(small.replacingOccurrences(of: "DP251139", with: "DP251140"))]),
            object(["creditLine": .string("Updated credit")]), object(omitting: ["primaryImageSmall"])
        ] {
            #expect(!preview.revalidated(with: update))
        }
        let updated = object(["metadataDate": .string("2026-03-01T00:00:00Z")], omitting: ["primaryImageSmall"])
        #expect(MetRights.preview(updated, objectID: id)?.url.absoluteString == original)
    }

    @Test func unversionedRecordsProvideOnlyMetadata() {
        for record in [object(omitting: ["metadataDate"]), object(["metadataDate": .string("unknown")]),
                       object(["metadataDate": .string("2026-02-28T04:58:01.027Z trailing")])] {
            #expect(MetRights.revision(record) == nil)
            #expect(MetRights.preview(record, objectID: id) == nil)
            let result = MetRights.evaluate(record, objectID: id)
            #expect(!result.openImage)
            #expect(result.citation.contains("metadata only"))
        }
    }
}
