#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FilePresentationTicketTests {
    @Test func dedicatedGrapherGrantNeverImpliesOrdinaryOpen() throws {
        func actions(_ name: String, _ state: String = "local", _ size: Int = 8,
                     kind: String = "file", authorized: Set<FileLocationAction> = [.open,.preview,.grapher,.reveal])
        throws -> Set<FileLocationAction> {
            let row = CJ.object(["name":.string(name), "kind":.string(kind), "id":.id(UUID()),
                                 "version":.string("revision"), "size":.int(size), "status":.string(state)])
            return try ResolvedLocationItem(row:row,provider:.apple,folder:"",allowed:authorized).actions
        }
        #expect(try actions("Graph.GCX") == [.grapher,.reveal])
        #expect(try actions("Graph.gcx", authorized:[.open,.preview]) == [])
        #expect(try actions("Graph.pdf", authorized:[.grapher]) == [])
        #expect(try actions("Graph.pdf","pendingUpload") == [.open,.preview,.reveal])
        #expect(try actions("Graph.png","synced") == [.open,.preview,.reveal])
        #expect(try actions("Graph.gcx","local",33 << 20) == [.reveal])
        #expect(try actions("Graph.gcx",kind:"package") == [.reveal])
        #expect(try actions("Graph.txt.app",kind:"folder") == [.reveal])
        for name in ["Data.gcx", "Report.txt"] {
            for status in ["cloudOnly","downloading","error","unknown","conflict"] {
                #expect(try actions(name,status) == [.reveal])
            }
        }
        for name in ["App.command","Page.webloc","Archive.zip","Script.sh","Music.mp3"] {
            #expect(try actions(name) == [.reveal])
        }
    }
}
#endif
