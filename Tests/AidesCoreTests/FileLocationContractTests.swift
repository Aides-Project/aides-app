import AidesCore
import Foundation
import Testing

struct FileLocationContractTests {
    @Test func roundTrip() throws {
        let ref = FileLocationReference(workspace: UUID(), area: UUID(), project: UUID(), page: UUID(),
                                        binding: UUID(), revision: "sealed")
        let location = FileLocation(reference: ref, provider: .apple, name: "Selected", device: UUID(),
                                    root: "Reports", status: .available, actions: [.browse, .details])
        let item = FileLocationItem(id: "ticket", name: "Note", kind: "file", version: "current", actions: [.details])
        let result = FileLocationReply(status: .partial, locations: [location], items: [item], next: 100)
        let data = try JSONEncoder().encode(result)
        #expect(try JSONDecoder().decode(FileLocationReply.self, from: data) == result)
        for action in FileLocationAction.allCases {
            let call = FileLocationRequest(workspace: ref.workspace, area: ref.area, project: ref.project,
                                           reference: ref, action: action, item: item.id)
            let bytes = try JSONEncoder().encode(call)
            #expect(try JSONDecoder().decode(FileLocationRequest.self, from: bytes) == call)
            let bad = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: action.rawValue, with: "shell")
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(FileLocationRequest.self, from: Data(bad.utf8))
            }
        }
    }
}
