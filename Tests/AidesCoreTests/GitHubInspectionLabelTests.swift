import AidesCore
import Foundation
import Testing

struct GitHubInspectionLabelTests {
    @Test func requiresPlainEnglishLabelsOnlyForSplitInspection() throws {
        let page = try JSONDecoder().decode(ComponentJSON.self, from:Data(#"""
        {"presentationVersion":4,"dataSources":[{"operation":"open-pulls"}],
         "actions":[{"id":"inspect","operation":"inspect","input":{"number":"$row.number","sha":"$row.sha","headSource":"$row.headSource"}}]}
        """#.utf8))
        let old = try JSONDecoder().decode(ComponentJSON.self, from:Data(#"""
        {"presentationVersion":4,"dataSources":[{"operation":"open-pulls"}],
         "actions":[{"id":"inspect","operation":"inspect","input":{"number":"$row.number","sha":"$row.sha"}}]}
        """#.utf8))
        var unrelated = try #require(page.objectValue)
        unrelated["dataSources"] = nil
        #expect(!ComponentMessages.githubInspection(.object(unrelated)))
        var english = [String:ComponentJSON]()
        for (group, fields) in ComponentMessages.githubLabels {
            for field in fields { english["ui." + group + "." + field] = .string(field) }
        }
        #expect(english.count == 15)
        try ComponentMessages(["en":.object(english), "zh-Hans":.object([:])]).validate(pages:[page])
        for key in english.keys {
            var partial = english
            partial[key] = nil
            #expect(throws: StorageError.self) { try ComponentMessages(["en":.object(partial)]).validate(pages:[page]) }
            partial[key] = .string("{value}")
            #expect(throws: StorageError.self) { try ComponentMessages(["en":.object(partial)]).validate(pages:[page]) }
            try ComponentMessages(["en":.object(partial)]).validate(pages:[old])
        }
    }
}
