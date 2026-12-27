import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatWeeklyReportFileTests {
    private let report = Data("""
        # Weekly reading report

        2026-12-21 – 2026-12-27

        You read for 280 minutes this week, averaging 40 minutes per day.

        Population standard deviation of daily reading time was 15.12 minutes.

        | Date | Activity | Minutes |
        | --- | --- | ---: |
        | 2026-12-21 | a&#124;b | 25 |
        | 2026-12-22 | x | 40 |
        | 2026-12-23 | y | 55 |
        | 2026-12-24 | z | 20 |
        | 2026-12-25 | &#60;img&#62; | 30 |
        | 2026-12-26 | Book | 65 |
        | 2026-12-27 | Notes | 45 |

        """.utf8)
    private let ref = ArtifactRef(id: UUID(), revision: 3)
    private let workspace = UUID(), message = UUID(), chat = UUID()
    private func request(_ purpose: ArtifactPurpose, reference: ArtifactRef? = nil) -> ArtifactAccess {
        ArtifactAccess(workspaceID: workspace, areaID: nil, chatID: chat, messageID: message,
                       reference: reference ?? ref, purpose: purpose)
    }
    private func descriptor(_ purpose: ArtifactPurpose, expiresAt: Date? = nil) -> ArtifactDescriptor {
        ArtifactDescriptor(access: request(purpose), format: .markdown, byteCount: report.count,
                           sha256: ArtifactFormat.digest(report), expiresAt: expiresAt)
    }
    private func block(_ name: String = "Weekly reading report.md") -> MessageBlock {
        MessageBlock(id: "weekly-report", kind: "file", fallback: name, artifact: ref)
    }

    @Test func previewAndFreshSaveUseSameVersionAndExactBytes() async throws {
        let display = try #require(descriptor(.display).verified(report, for: request(.display)))
        let preview = try #require(ChatWeeklyReportFile(display, block: block(), isAssistant: true))
        #expect(preview.paragraphs.count == 3)
        #expect(preview.rows.count == 8 && preview.rows[1] == ["2026-12-21", "a|b", "25"])
        #expect(preview.rows[5][1] == "<img>")
        let document = try await ChatDocument.from(display, attachment: nil, title: preview.title)
        #expect(document.name == block().fallback)
        guard case .text(let pages, _) = document.content else { Issue.record("Lost source"); return }
        let fresh = try #require(descriptor(.saveAs).verified(report, for: request(.saveAs)))
        #expect(fresh.sha256 == display.sha256 && fresh.access.reference == display.access.reference)
        #expect(fresh.data == Data(pages.joined().utf8))
        // Foundation may shorten /private/var to the /var symlink. Use the
        // physical test root, keeping the destination's O_NOFOLLOW_ANY check.
        let base = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(base) }
        let directory = URL(filePath: String(cString: base)).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appending(path: document.name)
        let destination = try ArtifactFileDestination(target, format: fresh.format)
        try destination.write(fresh.data, expiresAt: fresh.expiresAt)
        #expect(try Data(contentsOf: target) == display.data)
        #expect(throws: (any Error).self) { try destination.write(Data("other revision".utf8), expiresAt: nil) }
        #expect(try Data(contentsOf: target) == display.data)
        let other = directory.appending(path: "阅读周报.md")
        let expired = try ArtifactFileDestination(other, format: .markdown)
        #expect(throws: ArtifactFileDestination.Failure.restricted) {
            try expired.write(fresh.data, expiresAt: .distantPast)
        }
        #expect(!FileManager.default.fileExists(atPath: other.path))
        let alias = directory.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        #expect(throws: ArtifactFileDestination.Failure.destination) {
            try ArtifactFileDestination(alias.appending(path: "阅读周报.md"), format: .markdown)
        }
    }

    @Test func rejectsMismatchedLeaseRevisionPurposeAndUntrustedLabels() throws {
        let display = try #require(descriptor(.display).verified(report, for: request(.display)))
        let stale = ArtifactRef(id: ref.id, revision: ref.revision - 1)
        #expect(descriptor(.display).verified(report, for: request(.display, reference: stale)) == nil)
        #expect(descriptor(.display).verified(report, for: request(.saveAs)) == nil)
        #expect(descriptor(.saveAs, expiresAt: .distantPast).verified(report, for: request(.saveAs)) == nil)
        var different = report
        different[0] = 33
        #expect(descriptor(.saveAs).verified(different, for: request(.saveAs)) == nil)
        #expect(ChatWeeklyReportFile(display, block: block(), isAssistant: false) == nil)
        #expect(ChatWeeklyReportFile(display, block: block("../Weekly reading report.md"), isAssistant: true) == nil)
        #expect(ChatWeeklyReportFile(display, block: block("阅读周报.md"), isAssistant: true) == nil)
        let old = MessageBlock(id: "weekly-report", kind: "file", fallback: block().fallback, artifact: stale)
        #expect(ChatWeeklyReportFile(display, block: old, isAssistant: true) == nil)
    }
}
