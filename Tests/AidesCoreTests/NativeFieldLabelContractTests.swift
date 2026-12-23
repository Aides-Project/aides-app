import AidesCore
import Foundation
import Testing

struct NativeFieldLabelContractTests {
    private func files(_ key: String, profile: String, operation: String, linked: Bool = true,
                       view: Bool = true, arguments: Bool = true) throws -> [String:Data] {
        let route = try #require(AppleRoute.resolve(profile: profile, operation: operation))
        let manifest: [String:Any] = [
            "minAidesVersion":"0.8.1", "connectors":[["id":"custom","entry":"connector/custom.json"]],
            "views":[["entry":"views/demo.json","optionalRequires":linked ? ["connector:custom"] : []]]
        ]
        let descriptor: [String:Any] = ["adapter":"host","version":1,"capability":"apple",
                                       "profile":["id":profile],"action":route.action]
        let schema: [String:Any] = ["type":"object","additionalProperties":false]
        let op: [String:Any] = ["id":operation,"availability":[view ? "view" : "agent"],
                                "resources":["apple"],"effects":Array(route.effects),"execution":descriptor,
                                "input":schema,"output":schema]
        let page: [String:Any] = ["presentationVersion":4,"title":"Demo","layout":[["type":"text","text":"Demo"]]]
        let input: [String:Any] = ["component.json":manifest,"connector/custom.json":["operations":[op]],
                                   "views/demo.json":page,"locales/en.json":[key:arguments ? "{value}" : "Label"]]
        return try input.mapValues { try JSONSerialization.data(withJSONObject:$0) }
    }

    @Test func scopeFollowsViewConnectorAndOperation() throws {
        for (profile,operation,keys) in [
            ("apple.pages","templates",["ui.template_default","ui.template_clear","ui.template_next"]),
            ("apple.keynote","present",["ui.status.playing","ui.status.stopped"]),
            ("apple.pages","open",["ui.status.opened"]),
            ("apple.pages","savecopy",["ui.status.verified","ui.state.pendingUpload","ui.state.unknown"]),
            ("apple.numbers","inspect",["ui.kind.text","ui.kind.empty","ui.bool.true","ui.bool.false"])
        ] {
            for key in keys {
                let valid = try files(key,profile:profile,operation:operation,arguments:false)
                _ = try ComponentMessages.preflight(valid)
                let invalid = try files(key,profile:profile,operation:operation)
                #expect(throws: (any Error).self) { try ComponentMessages.preflight(invalid) }
            }
        }
        _ = try ComponentMessages.preflight(files("ui.status.verified",profile:"apple.pages",operation:"create",linked:false))
        _ = try ComponentMessages.preflight(files("ui.status.verified",profile:"apple.pages",operation:"create",view:false))
        _ = try ComponentMessages.preflight(files("ui.status.playing",profile:"apple.pages",operation:"create"))
        _ = try ComponentMessages.preflight(files("ui.state.private",profile:"apple.keynote",operation:"create"))
        _ = try ComponentMessages.preflight(files("ui.kind.number",profile:"apple.numbers",operation:"create"))
    }
}

extension NativeFieldLabelContractTests {
    @Test func webDAVLabelsAreOptionalAndScopedToLinkedCallers() throws {
        func validate(_ key: String, caller: String, linked: Bool = true) throws {
            let manifest: [String:Any] = [
                "minAidesVersion":"0.8.1","connectors":[["id":"custom","entry":"connector/custom.json"]],
                "widgets":[["entry":"widgets/demo.json","requires":linked ? ["connector:custom"] : []]]
            ]
            let op: [String:Any] = ["id":"snapshot","availability":[caller],"execution":[
                "adapter":"host","version":1,"capability":"service","action":"read","profile":["id":"webdav"]]]
            let page: [String:Any] = ["presentationVersion":4,"title":"Demo","layout":[["type":"text","text":"Demo"]]]
            let input: [String:Any] = ["component.json":manifest,"connector/custom.json":["operations":[op]],
                                       "widgets/demo.json":page,"locales/en.json":[key:"{value}"]]
            _ = try ComponentMessages.preflight(input.mapValues { try JSONSerialization.data(withJSONObject:$0) })
        }
        for key in ["ui.status.offline","ui.kind.folder","ui.kind.error","ui.status.pending"] {
            #expect(throws:(any Error).self) { try validate(key,caller:"widget") }
            try validate(key,caller:"view")
            try validate(key,caller:"widget",linked:false)
        }
        try validate("ui.kind.private",caller:"widget")
    }
}
