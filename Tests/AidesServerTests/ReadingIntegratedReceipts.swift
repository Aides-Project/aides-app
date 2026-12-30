#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

private final class IntegratedRunnerBundle: NSObject {}

/// Optional, short-lived wire responses for an isolated native reader test.
/// Never write a server store, bearer, folder grant, or recovery material.
struct ReadingReplay: Sendable {
    let folder: URL?

    init(scenario: String) throws {
        guard ["zh", "en"].contains(scenario), let path = ProcessInfo.processInfo.environment["AIDES_READING_REPLAY"] else {
            folder = nil
            return
        }
        let dir = URL(fileURLWithPath: path, isDirectory: true).appending(path: scenario)
        try #require(!FileManager.default.fileExists(atPath: dir.path))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        folder = dir
    }

    func write<T: Encodable>(_ value: T, _ name: String) throws {
        guard let folder else { return }
        var data = try AppJSON.encoder().encode(value)
        if name == "operations" {
            var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var entries = try #require(object["entries"] as? [[String: Any]])
            for i in entries.indices { entries[i]["deviceName"] = "Host" }
            object["entries"] = entries
            data = try JSONSerialization.data(withJSONObject: object)
        }
        try data.write(to: folder.appending(path: name + ".json"), options: .withoutOverwriting)
    }
}

extension ReadingIntegratedTests {
    static func verifyReceipts(_ f: OperationFixture, turn: ChatTurnIdentity, viewer: UUID, changes: [Change],
                               added: Int, failures: Int, output: ReadingReplay) async throws {
        let service = f.service, task = turn.taskID
        let progress = try await service.taskProgress(task, after: 0, deviceID: viewer)
        let event = try #require(progress.summary)
        let identity = try #require(ChatResultIdentity(event, turn: turn))
        #expect(!progress.reset && !progress.hasMore && event.status == .completed)
        #expect(event.workers?.map(\.stage) == [.completed, .completed])
        #expect(event.workers?.compactMap(\.assignment) == [.tableReview, .textReview])
        let summary = try await service.operationDetails(task, device: viewer, summaryOnly: true)
        let operations = try await service.operationDetails(task, device: viewer)
        let plan = try #require(summary.plan)
        #expect(identity.matches(plan) && operations.plan == plan)
        #expect(plan.steps.map(\.action) == [.inspect, .validate])
        #expect(plan.steps.allSatisfy { $0.status == .verified })
        let command = try #require(operations.entries.first { $0.action == .validate })
        #expect(command.exitCode == (failures > 0 ? 1 : 0))
        try output.write(progress, "progress")
        try output.write(operations, "operations")
        try output.write(summary, "summary")
        let context = CommandReadContext(workspaceID: turn.workspaceID, origin: turn.originMessageID,
                                         attemptID: turn.attemptID, sequence: event.sequence)
        var capture: UUID?
        for purpose: CommandDisplayRequest.Purpose in [.summary, .display, .testCases] {
            let request = CommandDisplayRequest(chatID: turn.chatID, operationID: command.id,
                                                 purpose: purpose, captureID: capture, context: context)
            let rows = try await service.commandDisplays(task, request: request, device: viewer)
            let row = try #require(rows.first)
            #expect(rows.count == 1 && row.id == command.id && row.exitCode == command.exitCode)
            let report = try #require(row.junit)
            #expect(report.status == .complete && report.passed == (3 - failures))
            #expect(report.failed == failures && report.skipped == 0)
            if purpose == .testCases {
                #expect(report.cases?.compactMap(\.name) == ["total", "average", "weekend"])
            } else { #expect(report.cases == nil) }
            try #require(row.captureID != nil)
            capture = row.captureID
            try output.write(rows, "commands-" + purpose.rawValue)
        }
        let edits = try await service.store.routedEditResult(task, device: viewer).summary
        #expect(edits.files.map(\.name).sorted() == changes.map(\.path).sorted() && edits.reviews.isEmpty)
        #expect(edits.files.allSatisfy { $0.status == .verified && $0.canUndo && !$0.undone })
        #expect(edits.files.compactMap(\.added).reduce(0, +) == added)
        #expect(edits.files.compactMap(\.removed).reduce(0, +) == 4)
        try output.write(edits, "edits")
        for file in edits.files {
            let response = try await service.store.routedEditResult(task, device: viewer, page: (edits.revision, file.id, 0))
            let page = try #require(response.detail)
            #expect(page.next == nil && page.file == file.id && !page.rows.isEmpty)
            try output.write(page, "page-\(file.id.uuidString)-0")
        }
    }

    static func verifySources(_ f: OperationFixture, turn: ChatTurnIdentity, viewer: UUID, chat: Chat,
                              photos: [ChatFileAttachment], output: ReadingReplay) async throws {
        let service = f.service, task = turn.taskID
        let state = await service.store.snapshot()
        let operations = OperationGateway(registry: .init(workspace: service.host.directory))
        let trace = try operations.trace(task, device: viewer, in: state)
        let citations = state.citationTrace(trace, task: task, device: viewer)
        let keys = Set(try #require(citations.displayPins).values)
        #expect(keys.count == 2)
        #expect(citations.anchors.count == 1 && Set(citations.anchors.values).isSubset(of: keys))
        try output.write(trace, "trace")
        try output.write(citations, "citations")
        for key in keys {
            let text = try operations.citation(task, key: key, device: viewer, in: state)
            #expect(text.contains("海雾散了") || text.contains("2026-12-21"))
            let evidence = try state.sourcePanel(task: task, key: key, device: viewer, text: text)
            try output.write(evidence, "source-" + key)
        }
        for message in chat.messages {
            var gallery = [Data]()
            for block in message.presentation?.blocks ?? [] {
                guard let ref = block.artifact else { continue }
                let access = ArtifactAccess(workspaceID: turn.workspaceID, areaID: turn.areaID, chatID: chat.id,
                                            messageID: message.id, reference: ref, purpose: .display)
                let item = try await service.authorizedArtifact(access, deviceID: viewer)
                #expect(item.descriptor.verified(item.data, for: access) != nil)
                let name = "artifact-\(message.id.uuidString)-\(ref.id.uuidString)"
                try output.write(item.descriptor, name)
                if let folder = output.folder {
                    try item.data.write(to: folder.appending(path: name + ".bin"), options: .withoutOverwriting)
                }
                switch block.kind {
                case "gallery":
                    #expect(item.format == .jpeg)
                    gallery.append(item.data)
                case "chart":
                    #expect(try ChatChart.decode(item.data).points.map(\.y) == [25, 40, 55, 20, 30, 65, 45])
                case "table":
                    let csv = try String(contentsOf: samples.appending(path: "week.csv"), encoding: .utf8)
                    #expect(item.data == VerifiedReplyTable(csv: csv)?.csv)
                case "file":
                    let checked = try #require(message.presentation?.blocks.first?.text)
                    #expect(item.format == .markdown && String(decoding: item.data, as: UTF8.self).contains(checked))
                    let save = ArtifactAccess(workspaceID: turn.workspaceID, areaID: turn.areaID, chatID: chat.id,
                                              messageID: message.id, reference: ref, purpose: .saveAs)
                    let saved = try await service.authorizedArtifact(save, deviceID: viewer)
                    #expect(item.data == saved.data && ref == saved.access.reference)
                case "canvas":
                    let program = String(decoding: item.data, as: UTF8.self)
                    #expect(item.format == .canvas && !program.contains("海雾散了") && !program.contains("第四章"))
                default: Issue.record("Unexpected artifact kind")
                }
            }
            #expect(gallery == photos.compactMap(\.image))
        }
        let blocks = try #require(chat.messages.last?.presentation?.blocks)
        let id = try #require(blocks.compactMap(\.componentChatID).first)
        let runner = Bundle(for: IntegratedRunnerBundle.self).bundleURL.deletingLastPathComponent()
            .appending(path: "AidesComponentRunner")
        try #require(FileManager.default.isExecutableFile(atPath: runner.path))
        let io = ComponentDelivery(testRunnerURL: runner)
        let card = try await service.visibleChatCard(task: task, id: id, device: viewer, delivery: io)
        #expect(card.rows.first?["items.title"] == .string("灯塔以南"))
        #expect(card.rows.first?["items.progress"] == .int(43))
        let result = try await service.visibleChatCardDestination(task: task, id: id, device: viewer, index: 0, delivery: io)
        #expect(result["record"] == .string("reading-test-01") && result["recordVersion"] == .int(7))
        try output.write(card, "card")
        try output.write(result, "destination")
    }
}
#endif
