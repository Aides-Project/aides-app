import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoLinkPolicyTests {
    private func links(_ profile: String, _ id: String, _ result: CJ, action: String = "read",
                       adapter: String = "host") -> [String] {
        let operation = CJ.object(["id": .string(id), "execution": .object([
            "adapter": .string(adapter), "version": .int(1), "capability": .string("service"),
            "profile": .object(["id": .string(profile)]), "action": .string(action)])])
        return ServiceLinks(operation: operation, result: result)?.destinations.map { $0.url.absoluteString } ?? []
    }

    @Test func manualOnlyPolicyDoesNotBlockOrdinaryReads() {
        func manual(_ profile: String, _ id: String) -> Bool {
            ServiceLinks.privateOutput(.object(["id": .string(id), "execution": .object([
                "adapter": .string("host"), "capability": .string("service"), "profile": .object(["id": .string(profile)])])]))
        }
        #expect(manual("zoom", "join"))
        #expect(manual("canva", "inspect"))
        #expect(!manual("zoom", "agenda"))
        #expect(!manual("canva", "search"))
        #expect(!manual("sec", "filings"))
        #expect(!manual("worldbank", "compare"))
    }

    @Test func zoomRequiresAnExactSecretFreeEntryAndMeetingMatch() {
        func join(_ url: String, _ id: String = "123456789") -> CJ {
            .object(["id": .string(id), "link": .string(url)])
        }
        let root = "https://zoom.us/j/", url = root + "123456789"
        for id in ["123456789", "1234567890", "12345678901"] {
            #expect(links("zoom", "join", join(root + id, id)) == [root + id])
        }
        for id in ["000000000", "12345678", "123456789012", "１２３４５６７８９", "123456789\n"] {
            #expect(links("zoom", "join", join(root + id, id)).isEmpty)
        }
        for invalid in [url + "#join", url + "?pwd=test", url + "/", root + "987654321", "zoommtg://zoom.us/join",
                        "https://zoom.us@bad.test/j/123456789", "https://zoom.us.evil.test/j/123456789",
                        "https://zoom.us:443/j/123456789", "https://us01.zoom.us/j/123456789",
                        "http://zoom.us/j/123456789", root + "%3123456789"] {
            #expect(links("zoom", "join", join(invalid)).isEmpty)
        }
        #expect(links("zoom", "join", .object(["id":.string("123456789"), "link":.string(url), "pwd":.string("x")])).isEmpty)
        #expect(links("zoomagent", "join", join(url)).isEmpty)
        #expect(links("zoom", "detail", join(url)).isEmpty)
        #expect(links("zoom", "join", join(url), adapter:"script").isEmpty)
        #expect(links("zoom", "join", join(url), action:"create").isEmpty)
    }

    @Test func canvaLimitsEditorToTheReviewedDesignAndPreviewsToShortLinks() {
        let id = "DEXAMPLE123", direct = "https://www.canva.com/design/" + id + "/review/edit"
        let short = "https://www.canva.com/d/a-b_c"
        func row(_ url: String) -> CJ { .object(["id":.string(id), "link":.string(url)]) }
        #expect(links("canva", "inspect", row(direct)) == [direct])
        #expect(links("canva", "commit", row(short), action:"update") == [short])
        #expect(links("canva", "generate", .object(["items":.array([row(short)])]), action:"create") == [short])
        #expect(links("canva", "generate", .object(["items":.array([row(short), row(direct)])]), action:"create").isEmpty)
        #expect(links("canva", "export", row(direct), action:"create").isEmpty)
        for bad in [direct + "?key=x", short + "#id", short + "/..", direct.replacingOccurrences(of:id,with:"DEXAMPLE321")] {
            #expect(links("canva", "copy", row(bad), action:"create").isEmpty)
        }
    }

    @Test func documentLinksRequireTheExactProductAndPickerSelection() {
        for (profile, path) in [("googledocs", "document"), ("googlesheets", "spreadsheets"), ("googleslides", "presentation")] {
            let operation = CJ.object(["id": .string("open"), "execution": .object([
                "adapter": .string("host"), "version": .int(1), "capability": .string("service"),
                "profile": .object(["id": .string(profile)]), "action": .string("read")])])
            let base = "https://docs.google.com/" + path + "/d/"
            func result(_ id: String, suffix: String = "") -> CJ {
                .object(["id":.string(id), "link":.string(base + id + "/edit" + suffix)])
            }
            let good = result("aB-123")
            let allowed = ServiceLinks(operation: operation, result: good)
            #expect(ServiceLinks.privateOutput(operation))
            #expect(allowed?.matches(resource: "aB-123") == true)
            #expect(allowed?.matches(resource: "ab-123") == false)
            #expect(allowed?.matches(resource: nil) == false)
            #expect(links(profile, "open", result("root")).isEmpty)
            #expect(links(profile, "open", result("aB-123", suffix:"?authuser=1")).isEmpty)
            #expect(links(profile + "agent", "open", good).isEmpty)
            #expect(links(profile == "googledocs" ? "googleslides" : "googledocs", "open", good).isEmpty)
        }
    }

    @Test func bookDestinationsMatchEachSpecificVolumeWorkOrEdition() {
        let google = "https://books.google.com/books?id=_LettPDhwR0C"
        let book = "https://openlibrary.org/books/OL123M"
        let work = "https://openlibrary.org/works/OL234W"
        func row(_ key: String, _ link: String) -> CJ {
            .object(["volume":.string(key), "id":.string(key), "link":.string(link)])
        }
        let results = CJ.object(["items":.array([row("_LettPDhwR0C", google), row("OL123M", book),
            row("OL234W", work), row("_LettPDhwR0C", google + "&source=extra"), row("OL123M", work),
            row("other", google), row("OL123M", "https://openlibrary.org/works/OL123M")])])
        #expect(links("googlebooks", "search", results) == [google])
        #expect(links("googlebookslibrary", "volumes", results) == [google])
        #expect(links("openlibrary", "lookup", results) == [book, work])
        #expect(links("openlibrary", "volumes", results).isEmpty)
        #expect(links("googlebookslibrary", "add", results, action:"update").isEmpty)
    }

    @Test func onlyMatchingPublicEvidenceBecomesClickable() {
        let url = "https://www.sec.gov/Archives/edgar/data/123/000000012324000001/0000000123-24-000001-index.htm"
        func filing(_ cik: String) -> CJ {
            .object(["url": .string(url), "accession": .string("0000000123-24-000001"), "cik": .string(cik)])
        }
        let rows = CJ.array([filing("0000000123"), filing("222")])
        #expect(links("sec", "filings", .object(["filings":rows])) == [url])
        #expect(links("sec", "review", .object(["facts":rows])) == [url])
        #expect(links("sec", "latest", .object(["items":rows])).isEmpty)
        let bank = "https://data.worldbank.org/indicator/NY.GDP.MKTP.CD?locations=US-GB"
        let result = CJ.object(["url":.string(bank + "\n" + bank + "&extra=x"),
                                "items":.array([.object(["indicator":.string("NY.GDP.MKTP.CD")])])])
        #expect(links("worldbank", "compare", result) == [bank])
        #expect(links("sec", "compare", result).isEmpty)
    }
}
