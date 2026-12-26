import AidesCore
import Testing
@testable import AidesServer

struct EcosystemGoogleCalendarContractTests {
    private func check(entry: String = "googlecalendar", minimum: String = "0.8.3",
                       origin: String = "https://www.googleapis.com", profile: String = "googlecalendar",
                       connection: String = "googlecalendar", adapter: String = "host", url: String? = nil,
                       caller: String = "view", capability: String = "service", action: String = "read",
                       extra: Bool = false) throws {
        var execution: [String:CJ] = [
            "adapter":.string(adapter),"version":.int(1),"capability":.string(capability),
            "action":.string(action),"profile":.object(["id":.string(profile)])
        ]
        execution["url"] = url.map(CJ.string)
        let op = CJ.object(["id":.string("events"),"connection":.string(connection),
                            "availability":.array([.string(caller)]),"execution":.object(execution)])
        var connections = [CJ.object(["id":.string(entry),"origin":.string(origin)])]
        if extra { connections.append(.object(["id":.string("alias"),"origin":.string(origin)])) }
        try GoogleDriveContract.validate(.object(["connections":.array(connections),"operations":.array([op])]),
                                         entry:entry,minimum:minimum)
    }

    @Test func sharedAuthorityDoesNotAuthorizeOtherProductsOrCallers() throws {
        for entry in ["blogger","searchconsole","searchconsoleagent"] {
            let caller = entry.hasSuffix("agent") ? "agent" : "view"
            try check(entry:entry,profile:entry,connection:entry,caller:caller)
            #expect(throws:StorageError.self) { try check(entry:entry,profile:entry,connection:"googlecalendar",caller:caller) }
            #expect(throws:StorageError.self) { try check(entry:entry,profile:"googledrive",connection:entry,caller:caller) }
            #expect(throws:StorageError.self) {
                try check(entry:entry,profile:entry,connection:entry,caller:caller == "agent" ? "view" : "agent")
            }
        }
    }

    @Test func calendarUsesOnlyItsReviewedHostProfile() throws {
        try check()
        try check(caller:"widget")
        try check(caller:"automation",capability:"sync",action:"refresh")
        #expect(GoogleDriveContract.reserves("https://www.googleapis.com/calendar/v3"))
        #expect(throws:StorageError.self) { try check(entry:"alias") }
        #expect(throws:StorageError.self) { try check(minimum:"0.8.2") }
        #expect(throws:StorageError.self) { try check(origin:"https://drive.googleapis.com") }
        #expect(throws:StorageError.self) { try check(origin:"https://www.googleapis.com/drive") }
        #expect(throws:StorageError.self) { try check(profile:"googledrive") }
        #expect(throws:StorageError.self) { try check(connection:"googledrive") }
        #expect(throws:StorageError.self) { try check(adapter:"http") }
        #expect(throws:StorageError.self) { try check(url:"https://www.googleapis.com/drive/v3/files") }
        #expect(throws:StorageError.self) { try check(caller:"agent") }
        #expect(throws:StorageError.self) { try check(caller:"automation") }
        #expect(throws:StorageError.self) { try check(caller:"automation",capability:"sync") }
        #expect(throws:StorageError.self) { try check(extra:true) }
    }
}
