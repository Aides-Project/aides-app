import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AppleImpactTests {
    @Test func allApprovalPathsHaveTrustedNotices() throws {
        #expect(Set(AppleRoute.all.map(\.profile)).count == 15)
        var reached = Set<AppleImpact>()
        let samples: [[String:CJ]] = [
            [:], ["span":.string("this")], ["span":.string("future")],
            ["field":.string("name")], ["entry":.string("selected")],
            ["format":.string("csv")], ["format":.string("pptx")], ["includeNotes":.bool(true)],
            ["isPublic":.bool(true)], ["isPublic":.bool(false)], ["source":.string("file")],
            ["text":.string("untrusted"),"find":.string("untrusted")]
        ]
        for route in AppleRoute.all {
            let descriptor = CJ.object(["effects":.array(route.effects.map(CJ.string))])
            let manual = ComponentInvocation.needsApproval(descriptor, payload:.object(["readOnly":.bool(false)]))
            for sample in samples {
                let message = AppleHost.impact(route, input:.object(sample))
                #expect((message != nil) == manual, "\(route.profile) / \(route.operation)")
                guard let message else { continue }
                #expect(!message.contains("untrusted"))
                for line in message.components(separatedBy:"\n") {
                    reached.insert(try #require(AppleImpact(rawValue:line)))
                }
            }
        }
        #expect(reached == Set(AppleImpact.allCases))
    }

    @Test func warningsDistinguishScopeAndDestination() throws {
        func lines(_ profile: String, _ operation: String, _ values: [String:CJ] = [:]) throws -> [AppleImpact] {
            let route = try #require(AppleRoute.resolve(profile:"apple." + profile, operation:operation))
            return AppleImpact.lines(route, input:.object(values))
        }
        #expect(try lines("numbers", "export", ["format":.string("csv")]) == [.iwork, .newFile, .csv])
        #expect(try lines("numbers", "export", ["format":.string("xlsx")]) == [.iwork, .newFile, .workbook])
        #expect(try lines("pages", "replace", ["find":.string("")]).contains(.pagesReplace))
        #expect(try lines("pages", "replace", ["find":.string("one")]).contains(.pagesFind))
        #expect(try lines("keynote", "image") == [.iwork, .newFile, .keynoteNative, .image])
        #expect(try lines("keynote", "inspect") == [.inspect, .iwork])
        #expect(try lines("keynote", "inspect", ["includeNotes":.bool(true)]).contains(.keynoteInspect))
        #expect(try lines("keynote", "export", ["format":.string("pptx")]) == [.iwork, .newFile, .keynoteExport, .keynotePPTX])
        #expect(try lines("keynote", "present") == [.present])
        #expect(try lines("keynote", "stop") == [.stop])
        #expect(try lines("photos", "export") == [.photoExport])
        #expect(try lines("photos", "removefromalbum") == [.albumRemove, .photoSync])
        #expect(try lines("contacts", "update", ["field":.string("phone")]) == [.contactAdd, .contacts])
        #expect(try lines("contacts", "update", ["entry":.string("selected")]) == [.contactReplace, .contacts])
        #expect(try lines("music", "append", ["isPublic":.bool(false)]) == [.playlistPrivate])
        #expect(try lines("music", "append", ["isPublic":.bool(true)]) == [.playlistPublic])
        #expect(try lines("music", "append") == [.playlistUnknown])
        #expect(try lines("files", "reveal") == [.reveal])
        #expect(try lines("files", "open") == [.openFile])
        #expect(try lines("files", "preview") == [.preview])
        #expect(try lines("files", "grapher") == [.grapher])
        #expect(try lines("files", "download") == [.download])
        #expect(try lines("translation", "download") == [.translation])
        #expect(try lines("translation", "translate").isEmpty)
        #expect(try lines("dictionary", "lookup").isEmpty)
        #expect(try lines("weather", "forecast") == [.weather])
    }
}
