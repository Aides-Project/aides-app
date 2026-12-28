// The same paired service, selection, submission, queue and dispatch as the
// isolated receiver. Only draft/localReply uses a real, offline model.
import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesExecution
@testable import AidesServer

// INCLUDE MLX FIXTURE
// INCLUDE MLX REPLAY

struct OfflineAboutMeProbe {
    private struct Final: Encodable {
        let id: String
        let text: String
    }

    @Test func evaluateSyntheticDrafts() async throws {
        let root = URL(fileURLWithPath: __SYNTHETIC_DIRECTORY__).resolvingSymlinksInPath()
        if try MLXExperiment.relaunchIfNeeded(in: root, probe: "OfflineAboutMeProbe", denyNetwork: true) { return }
        let options = try JSONDecoder().decode(MLXExperiment.Options.self, from: Data(contentsOf: root.appending(path: "mlx.json")))
        let snapshot = try MLXExperiment(options: options, root: root)
        let harness = AboutMeGatewayTests()
        let text = try String(contentsOf: root.appending(path: "rows.jsonl"), encoding: .utf8)
        var output = Data()
        var finals = Data()
        let export = __EXPORT_FINALS__
        for line in text.split(whereSeparator: \.isNewline) {
            let row = try JSONDecoder().decode(AboutMeGatewayTests.Row.self, from: Data(line.utf8))
            let sink: ((String) throws -> Void)?
            if export {
                sink = { answer in
                    finals.append(try JSONEncoder().encode(Final(id: row.id, text: answer)))
                    finals.append(10)
                }
            } else { sink = nil }
            let receipt = try await harness.evaluate(row, using: { try await snapshot.gateway($0) }, privateFinal: sink)
            output.append(try JSONEncoder().encode(receipt))
            output.append(10)
        }
        try output.write(to: root.appending(path: "receipts.jsonl"), options: .withoutOverwriting)
        if export {
            let url = root.appending(path: "finals.jsonl")
            guard FileManager.default.createFile(atPath: url.path, contents: finals,
                                                  attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }
}
