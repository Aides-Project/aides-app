import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditOriginalTests {
    @Test func downloadIsBoundToExactRequestAndExpires() throws {
        let request = ProjectEditOriginalRequest(revision: 4, file: UUID(), binding: UUID(), target: UUID())
        let bytes = Data("old\r\ntext".utf8)
        let run = UUID()
        let original = ProjectEditOriginal(request: request, run: run, expires: .now.addingTimeInterval(60),
                                           digest: LocalImport.digest(bytes), bytes: bytes)
        #expect(original.matches(request, run: run))
        #expect(!original.matches(request, run: UUID()))
        #expect(!original.matches(request, run: run, now: original.expires))
        let body = try AppJSON.encoder().encode(request)
        let extra = Data(("{\"path\":\"private\"," + String(decoding: body, as: UTF8.self).dropFirst()).utf8)
        #expect(throws: (any Error).self) { try AppJSON.decoder().decode(ProjectEditOriginalRequest.self, from: extra) }
    }
}
