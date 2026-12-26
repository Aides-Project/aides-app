import Foundation
import Testing
@testable import AidesServer

struct EcoE01aCommandTests {
    @Test func onlyFreeBusyIsAReadOnlyGoogleCalendarPOST() throws {
        func plan(_ profile: String = "googlecalendar", path: String = "freeBusy",
                  origin: String = "https://www.googleapis.com/calendar/v3", action: String = "read") throws -> ServicePlan {
            try ServiceCommand.query(.object([:])).prepare(on:ServiceEndpoint(official:origin),
                path:[path],action:action,headers:[:],profile:profile)
        }
        let request = try plan()
        #expect(request.method == "POST")
        #expect(!request.mutating)
        #expect(throws: ComponentAdapterError.denied) { try plan("googlecalendaragent") }
        #expect(throws: ComponentAdapterError.denied) { try plan(path:"events") }
        #expect(throws: ComponentAdapterError.denied) { try plan(origin:"https://www.googleapis.com/calendar/v2") }
        #expect(throws: ComponentAdapterError.denied) { try plan(origin:"https://other.invalid/calendar/v3") }
        #expect(throws: ComponentAdapterError.denied) { try plan(action:"create") }
    }
}
