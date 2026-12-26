import AidesCore
import Testing
@testable import AidesServer

struct DataPurposeConsentTests {
    @Test func bindingDefaultsAndIndependentResourceCaps() throws {
        #expect(try DataPurposeConsent(.object([:])).user == [.display])
        let consent = try DataPurposeConsent(.object([
            "dataPurposes": .array([.string("display"), .string("localModel")]),
            "resourcePurposes": .object([
                "private": .array([.string("display")]),
                "public": .array([.string("display"), .string("localModel"), .string("cloudModel")])
            ])
        ]))
        #expect(consent.ceiling(for: ["public"]) == [.display, .localModel])
        #expect(consent.ceiling(for: ["private", "public"]) == [.display])
        #expect(consent.ceiling(for: ["other"]).isEmpty)
        #expect(consent.ceiling(for: []).isEmpty)
    }

    @Test func oldClientAndNewConnectionDoNotRestorePermissions() throws {
        let previous = CJ.object([
            "dataPurposes": .array([.string("storage")]),
            "resourcePurposes": .object(["one": .array([])]), "connection": .string("old")
        ])
        var fields = ["resources": CJ.array([.string("one")])]
        try DataPurposeConsent.save(.object(["connection": .string("old")]), previous: previous, into: &fields)
        #expect(fields["dataPurposes"] == previous["dataPurposes"])
        #expect(fields["resourcePurposes"] == previous["resourcePurposes"])
        try DataPurposeConsent.save(.object(["connection": .string("new")]), previous: previous, into: &fields)
        #expect(fields["dataPurposes"] == .array([]))
        #expect(fields["resourcePurposes"] == .object([:]))
    }

    @Test func malformedAuthorizationsAreRejected() {
        let bad: [CJ] = [.null, .string("display"), .array([.string("all")]),
                         .array([.bool(true)]), .array([.string("index"), .string("index")])]
        for value in bad {
            #expect(throws: ComponentAdapterError.denied) {
                try DataPurposeConsent(.object(["dataPurposes": value]))
            }
            #expect(throws: ComponentAdapterError.denied) {
                try DataPurposeConsent(.object(["resourcePurposes": .object(["one": value])]))
            }
        }
        #expect(throws: ComponentAdapterError.denied) {
            var fields = ["resources": CJ.array([.string("one")])]
            try DataPurposeConsent.save(.object(["resourcePurposes": .object(["other": .array([])])]),
                                       previous: nil, into: &fields)
        }
    }
}
