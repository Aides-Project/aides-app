import Foundation
import Testing
@testable import AidesCore

struct ExplicitFileActionTests {
    @Test func aDeviceTurnPreservesOnlyItsDeclaredAction() throws {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        for action in [nil] + FileAction.allCases.map(Optional.some) {
            var turn = DeviceTurn(id: UUID(), chat: UUID(), origin: UUID(), host: nil,
                                  target: UUID(), action: action, clarify: false, cloud: false)
            turn.grantVersion = UUID()
            let decoded = try decoder.decode(DeviceTurn.self, from: encoder.encode(turn))
            #expect(decoded == turn)
            #expect(decoded.action == action)
        }
    }

    @Test func filenamesAndProseAreNotActions() throws {
        for name in ["保存成功", "请重命名", "list files", "save this report.txt", "organize records"] {
            #expect(FileAction.leaf(name))
            let data = try JSONEncoder().encode(name)
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(FileAction.self, from: data) }
        }
        for invalid in ["", "../read", ".hidden", "read/file", "save:", "rename\n", "a\u{202e}b"] {
            #expect(!FileAction.leaf(invalid))
        }
    }
}
