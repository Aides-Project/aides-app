import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatWeeklyProjectSaveTests {
    private let area = UUID(), project = UUID(), target = UUID(), binding = UUID(), chat = UUID()
    private let report = ArtifactRef(id: UUID(), revision: 3)
    private let requestID = UUID(), message = UUID(), workspace = UUID()
    private let bytes = Data("# 阅读周报\n".utf8)

    private func fixture(_ mode: ProjectEditMode = .direct, available: Bool = true,
                         purpose: ArtifactPurpose = .saveAs, expired: Bool = false,
                         ops: [ProjectEditKind] = [.create, .delete]) -> WeeklyProjectSave {
        let grant = ProjectEditBinding(revision: binding, target: target, folder: "Workspace",
                                       access: .init(mode: mode, recursive: true,
                                                     exclusions: ["No.md"], operations: ops))
        let access = ArtifactAccess(workspaceID: workspace, areaID: area, chatID: chat, messageID: message,
                                    reference: report, purpose: purpose)
        return .init(folder: .init(project: project, area: area, binding: grant, available: available),
                     report: .init(access: access, format: .markdown, byteCount: bytes.count,
                                   sha256: ArtifactFormat.digest(bytes), expiresAt: expired ? .distantPast : nil))
    }

    @Test func requestPinsFolderAndRevisionAndNeverSendsFileBytes() throws {
        for mode in [ProjectEditMode.direct, .ask] {
            let save = fixture(mode)
            let request = try #require(save.request(name: "本周.md", id: requestID))
            #expect(request.valid && request.report.reference == report && request.id == requestID)
            #expect(request.binding == binding && request.target == target && request.project == project)
            #expect(request.digest == ArtifactFormat.digest(bytes) && request.report == save.report.access)
            #expect(save.request(name: request.name, id: requestID) == request)
            let body = try JSONEncoder().encode(request)
            let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(Set(fields.keys) == ["id", "report", "digest", "project", "binding", "target", "name"])
            #expect(!String(decoding: body, as: UTF8.self).contains("阅读周报"))
        }
    }

    @Test func refusesStaleUnavailableOrOutOfScopeRequests() {
        for candidate in [fixture(.readOnly), fixture(available: false), fixture(purpose: .display),
                          fixture(expired: true), fixture(ops: [.modify]), fixture(ops: [.create])] {
            #expect(candidate.request(name: "week.md", id: requestID) == nil)
        }
        for name in ["../week.md", "folder/week.md", ".secret.md", "NO.md", "secrets.md",
                     "week.txt", "/week.md", "week.md\u{202E}file.md"] {
            #expect(fixture().request(name: name, id: requestID) == nil)
        }
    }

    private func result(_ status: ProjectEditStatus = .verified, review: Bool = false,
                        undone: Bool = false, name: String = "week.md", kind: ProjectEditKind = .create,
                        otherTarget: Bool = false, otherBinding: Bool = false) -> ProjectEditResults {
        let op = UUID(), file = UUID()
        let row = ProjectEditFile(id: file, operation: op, order: 1, kind: kind, name: name,
                                  destination: nil, status: status, reason: nil, added: nil, removed: nil,
                                  undone: undone, canUndo: false, canRedo: false, expires: nil, action: .apply)
        let approval = ProjectEditReview(id: op, fingerprint: ArtifactFormat.digest(bytes), sequence: 1,
                                         expires: .distantFuture, selected: [file], action: .apply)
        return .init(run: UUID(), chat: chat, area: area, project: project,
                     target: otherTarget ? UUID() : target, binding: otherBinding ? UUID() : binding,
                     revision: 1, files: [row], reviews: review ? [approval] : [])
    }

    @Test func onlyTheExactVerifiedCreationCanClaimSuccess() throws {
        let request = try #require(fixture().request(name: "week.md", id: requestID))
        func outcome(_ result: ProjectEditResults) -> WeeklyProjectSave.Outcome {
            .verify(result, for: request)
        }
        #expect(outcome(result()) == .saved)
        #expect(outcome(result(.pending, review: true)) == .review)
        #expect(outcome(result(.conflict)) == .conflict)
        #expect(outcome(result(.denied)) == .blocked)
        for unconfirmed in [result(.unknown), result(.dispatched), result(.pending), result(undone: true),
                            result(otherTarget: true), result(otherBinding: true), result(kind: .modify),
                            result(name: "other.md"), result(review: true)] {
            #expect(outcome(unconfirmed) == .unknown)
        }
    }
}
