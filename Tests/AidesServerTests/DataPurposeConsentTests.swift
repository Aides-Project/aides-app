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
            "resources": .array([.string("one")]), "dataPurposes": .array([.string("storage")]),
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

    @Test func resourceExpansionAndExplicitRestrictionReset() throws {
        let previous = CJ.object([
            "dataPurposes": .array([.string("display"), .string("cloudModel")]),
            "resourcePurposes": .object(["one": .array([])]), "resources": .array([.string("one")])
        ])
        var fields = ["resources": CJ.array([.string("one"), .string("two")])]
        try DataPurposeConsent.save(.object([:]), previous: previous, into: &fields)
        #expect(fields["dataPurposes"] == .array([.string("display")]))
        #expect(try DataPurposeConsent(.object(fields)).ceiling(for: ["two"]).isEmpty)
        try DataPurposeConsent.save(.object(["resourcePurposes": .null]), previous: previous, into: &fields)
        #expect(fields["resourcePurposes"] == nil)
        #expect(try DataPurposeConsent(.object(fields)).ceiling(for: ["two"]) == [.display])
    }

    @Test func opaqueRootsDoNotNormalizeAcrossPermissions() throws {
        let exact = "caf\u{e9}", other = "cafe\u{301}"
        let map = CJ.object([exact: .array([.string("display")])])
        let consent = try DataPurposeConsent(.object(["resourcePurposes": map]))
        #expect(consent.ceiling(for: [exact]) == [.display])
        #expect(consent.ceiling(for: [other]).isEmpty)
        #expect(throws: ComponentAdapterError.denied) {
            var fields = ["resources": CJ.array([.string(other)])]
            try DataPurposeConsent.save(.object(["resourcePurposes": map]), previous: nil, into: &fields)
        }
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

extension DataPurposeConsentTests {
    @Test func legacyAccountChangeKeepsOriginalSettingsShape() throws {
        var fields = ["connection": CJ.string("new")]
        try DataPurposeConsent.save(.object(fields), previous: .object(["connection": .string("old")]), into: &fields)
        #expect(fields == ["connection": CJ.string("new")])
        let prior = CJ.object(["operations": .array([.string("read")]),
                               "dataPurposes": .array([.string("localModel")])])
        fields = ["operations": .array([.string("read"), .string("write")])]
        try DataPurposeConsent.save(.object(fields), previous: prior, into: &fields)
        #expect(fields["dataPurposes"] == .array([]))
    }
}
