#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// Change the actual selected document, the authorized check input, and
/// the number of available project targets before accepting the request.
enum ReadingVariant: String {
    case zero, missing

    func records(_ data: Data) throws -> Data {
        let text = String(decoding: data, as: UTF8.self)
        let sunday = "2026-12-27,读书笔记,45"
        try #require(text.contains(sunday))
        let replacement = self == .zero ? "2026-12-27,读书笔记,0" : ""
        return Data(text.replacingOccurrences(of: sunday + "\n", with: replacement.isEmpty ? "" : replacement + "\n").utf8)
    }

    func script(_ source: String) -> String {
        // Keep all three original assertions to catch stale data on purpose.
        source.replacingOccurrences(of: "30 65 45;", with: self == .zero ? "30 65 0;" : "30 65;")
    }

    func verify(_ f: OperationFixture, turn: ChatTurnIdentity, reply: Message, reader: UUID,
                changes: [ReadingIntegratedTests.Change]) async throws {
        let blocks = try #require(reply.presentation?.blocks)
        func read(_ kind: String, _ purpose: ArtifactPurpose) async throws -> Data {
            let ref = try #require(blocks.first { $0.kind == kind }?.artifact)
            let access = ArtifactAccess(workspaceID: turn.workspaceID, areaID: turn.areaID, chatID: turn.chatID,
                                        messageID: turn.taskID, reference: ref, purpose: purpose)
            return try await f.service.authorizedArtifact(access, deviceID: reader).data
        }
        let csv = try await read("table", .display)
        let table = try #require(VerifiedReplyTable(csv: String(decoding: csv, as: UTF8.self)))
        let points = try await ChatChart.decode(read("chart", .display)).points
        let report = String(decoding: try await read("file", .export), as: UTF8.self)
        let math = blocks.filter { $0.kind == "math" }.compactMap(\.text)
        let checked = try #require(blocks.first?.text)
        #expect(reply.text == "Reading summary from the selected documents.")
        #expect(checked.contains("235") && report.contains(checked))
        #expect(!reply.text.contains("280") && !report.contains("280"))
        if self == .zero {
            #expect(points.map(\.y) == [25, 40, 55, 20, 30, 65, 0])
            #expect(table.rows.last == ["2026-12-27", "读书笔记", "0"])
            #expect(checked.contains("33.57") && checked.contains("65"))
            #expect(report.contains("20.3"))
            #expect(math.isEmpty)
            #expect(blocks.contains { $0.kind == "canvas" })
        } else {
            #expect(points.map(\.y) == [25, 40, 55, 20, 30, 65])
            #expect(table.rows.count == 6 && table.rows.last?.first == "2026-12-26")
            #expect(checked.contains("6 of 7") && checked.contains("2026-12-27"))
            #expect(!report.contains("33.57") && report.contains("Missing"))
            #expect(math.isEmpty && !blocks.contains { $0.kind == "canvas" })
        }
        for file in changes {
            #expect(try Data(contentsOf: f.folder.appending(path: file.path)) == Data(file.after.utf8))
        }
    }
}
#endif
