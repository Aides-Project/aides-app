import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ServiceReadSummaryTests {
    typealias JSON = ComponentJSON
    private func operation() throws -> JSON {
        try JSONDecoder().decode(JSON.self,from:Data(#"""
        {"id":"search","availability":["view"],"connection":"youtubepublic",
         "execution":{"adapter":"host","version":1,"capability":"service","action":"read","profile":{"id":"youtubepublic"}},
         "output":{"type":"object","required":["summary","items"],"properties":{
          "summary":{"type":"array","minItems":1,"maxItems":1,"items":{"type":"object","required":["status"],
           "properties":{"status":{"type":"string","enum":["ok","empty","timeout","offline","invalidPage","restricted","unavailable","rateLimited"]},
           "retryAfter":{"type":"integer","minimum":0}}}},
          "items":{"type":"array"}}}}
        """#.utf8))
    }

    private func read(_ code: String, delay: JSON? = nil) -> JSON {
        let summary = JSON.object(["status":.string(code)]).updating("retryAfter",delay)
        return .object(["summary":.array([summary]),"items":.array([])])
    }

    @Test(arguments:["timeout","offline","invalidPage","restricted","unavailable","rateLimited","empty"])
    func deniedPageAndTransientErrorsAreNotEmptySearchResults(_ code: String) throws {
        let operation = try operation()
        let result = read(code,delay:["unavailable","rateLimited"].contains(code) ? .number(12) : nil)
        let summary = try #require(ExternalServiceState.notice(result,for:operation))
        let warning = PresentationResult.warning(result:result,itemsKey:"items",summary:summary)
        #expect((warning == nil) == (code == "empty"))
        if code == "timeout" { #expect(warning == ExternalServiceState.timedOut.message) }
        if code == "invalidPage" {
            #expect(warning != ExternalServiceState.unavailable.message)
            #expect(warning?.contains("invalidPage") == false)
        }
        if ["unavailable","rateLimited"].contains(code) {
            #expect(summary.retryAfter == 12)
            #expect(warning?.contains("12") == true)
        }
    }

    @Test func noGuessFromUserDataAndNoUntrustedDiagnosticText() throws {
        let op = try operation()
        let specimen = read("timeout")
        #expect(ExternalServiceState.notice(specimen) == nil)
        #expect(PresentationResult.warning(result:specimen,itemsKey:"items",summary:nil) == nil)
        #expect(ExternalServiceState.notice(specimen,for:op.updating("output",nil)) == nil)
        let exec = try #require(op["execution"])
        #expect(ExternalServiceState.notice(specimen,for:op.updating("execution",exec.updating("action",.string("create")))) == nil)
        #expect(ExternalServiceState.notice(specimen,for:op.updating("execution",exec.updating("profile",.null))) == nil)
        let row = JSON.object(["title":.string("timeout"),"status":.string("offline")])
        let ok = read("ok").updating("items",.array([row]))
        #expect(ExternalServiceState.notice(ok,for:op)?.message == nil)
        let bad = read("private text",delay:.string("private text"))
        #expect(ExternalServiceState.notice(bad,for:op)?.message == ExternalServiceState.unavailable.message)
        #expect(ExternalServiceState.notice(read("rateLimited",delay:.number(-2)),for:op)?.retryAfter == nil)
        #expect(ExternalServiceState.notice(specimen.updating("summary",nil),for:op)?.message != nil)
    }

    @Test func visibleColumnChoicesDoNotMaskEmptyGridOrPretendARequestFinished() throws {
        let content = try JSONDecoder().decode(JSON.self,from:Data(#"""
        {"title":"Grid","layout":[
          {"type":"stack","visibleWhen":"columns","children":[{"type":"table","source":"catalog","fields":["name"]}]},
          {"type":"picker","id":"sort","source":"catalog","fields":["id","name"]},
          {"type":"table","source":"records","fields":["name"]}],
         "dataSources":[{"id":"catalog","operation":"catalog"},{"id":"records","operation":"records"}]}
        """#.utf8))
        let page = try ComponentPage(content)
        let metadata = JSON.object(["items":.array([.object(["name":.string("Column")])])])
        for show in [true,false] {
            let state = JSON.object(["columns":.bool(show)])
            #expect(!page.primaryListEmpty(data:["catalog":metadata],fields:state))
            #expect(page.primaryListEmpty(data:["catalog":metadata,"records":.object(["items":.array([])])],fields:state))
            #expect(!page.primaryListEmpty(data:["catalog":metadata,"records":metadata],fields:state))
        }
    }
}
