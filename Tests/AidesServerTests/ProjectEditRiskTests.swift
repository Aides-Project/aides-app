import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditRiskTests {
    private func item(_ before: String?, _ after: String?, name: String = "src/report.py") -> ProjectEditItem {
        .init(id: UUID(), kind: before == nil ? .create : after == nil ? .delete : .modify, name: name,
              destination: nil, before: before, after: after, beforeDigest: nil, afterDigest: nil,
              beforeBytes: before?.utf8.count ?? 0, afterBytes: after?.utf8.count ?? 0, status: .pending)
    }

    @Test func completeCandidateUsesActualChange() {
        let local = item("\u{feff}title = '一'\r\nkeep", "\u{feff}title = '二'\r\nkeep")
        #expect(ProjectEditRiskPolicy.risk([local]) == .ordinary)
        #expect(ProjectEditRiskPolicy.risk([item("A", "")]) == .review)
        #expect(ProjectEditRiskPolicy.risk([item("甲", "乙")]) == .review)
        #expect(ProjectEditRiskPolicy.risk([item("Title\n", "   \n")]) == .review)
        #expect(ProjectEditRiskPolicy.risk([item("", "new")]) == .ordinary)
        #expect(ProjectEditRiskPolicy.risk([item("old", nil)]) == .review)
        #expect(ProjectEditRiskPolicy.risk([item("old", "new")]) == .review)
        var first = item("abcdefgh", "abcd1234")
        first.status = .verified
        let second = item("abcd1234", "98761234")
        #expect(ProjectEditRiskPolicy.risk([second]) == .ordinary)
        #expect(ProjectEditRiskPolicy.risk([second], prior: [first]) == .review)
    }

    @Test func classifyWholeGroupBeforeAuthorization() {
        let plain = item(nil, "def test_zero(): pass", name: "reading/tests/test_weekly.py")
        #expect(ProjectEditRiskPolicy.risk([plain]) == .ordinary)
        for name in ["AGENTS.md", "hooks/pre-push", "Package.swift", "package.json", "policy.json", "run.sh"] {
            #expect(ProjectEditRiskPolicy.risk([plain, item(nil, "x", name: name)]) == .review)
        }
        for name in ["secrets.json", "check.sh", "private.key", "password.txt", "data/../test", ".git/config"] {
            #expect(ProjectEditRiskPolicy.risk([plain, item(nil, "x", name: name)]) == .blocked)
        }
        #expect(ProjectEditRiskPolicy.risk([plain, item(nil, "password: fixture")]) == .blocked)
        #expect(ProjectEditRiskPolicy.risk([item("password: fixture", "ok")]) == .blocked)
        #expect(ProjectEditRiskPolicy.risk([item(nil, "#!/bin/sh\n")]) == .review)
        #expect(ProjectEditRiskPolicy.risk([item(nil, "bad\0data")]) == .blocked)
        #expect(ProjectEditRiskPolicy.risk([item(nil, "bad\u{202e}data")]) == .review)
    }

    @Test func largeCandidatesNeverBumpLegacyLimits() {
        let bytes = ProjectEditBudget.directFileBytes
        #expect(ProjectEditRiskPolicy.risk([item(nil, String(repeating: "a", count: bytes))]) == .ordinary)
        #expect(ProjectEditRiskPolicy.risk([item(nil, String(repeating: "a", count: bytes + 1))]) == .review)
        let over = String(repeating: "a", count: ProjectEditBudget.hardFileBytes + 1)
        #expect(ProjectEditRiskPolicy.risk([item(nil, over)]) == .blocked)
        #expect(throws: (any Error).self) {
            try ProjectEditChoice.validate([.init(kind: .create, name: "large.txt", text: over)])
        }
    }

    @Test func buildInputsAndCredentialVariantsAreNotOrdinaryProjectFiles() {
        let summary = item(nil, "ready", name: "README.md")
        for path in ["Directory.Build.targets", "Directory.Build.props", "Directory.Packages.props",
                     "src/Tool.csproj", "CMakePresets.json", "CMakeUserPresets.json", "composer.json",
                     "build.xml", "BUILD.bazel", "WORKSPACE", "sub/defs.bzl", "meson.build", "build.ninja",
                     "makefile.local", "buildSrc/src/Main.kt", "settings.gradle.kts", "AGENTS.override.md",
                     "dev/Review.instructions.md", "tools/ＢＵＩＬＤ.bazel"] {
            #expect(ProjectEditRiskPolicy.target(path) == .review, "\(path)")
            #expect(ProjectEditRiskPolicy.risk([summary, item(nil, "{}", name: path)]) == .review, "\(path)")
        }
        for path in ["client-secrets.json", "client_secret_123.apps.googleusercontent.com.json",
                     "auth/CLIENT.SECRETS.test.json", "clientSecrets.json", "client-ｓｅｃｒｅｔｓ.json",
                     "server-credentials.json", "serviceAccountKey.json", "keys/Api-Keys.prod.json",
                     "access-token.dev.json", "private_key.pem.backup", "AuthKey_Test.p8", "signing.jks",
                     "hooks/client-secrets.json", "client-secrets/report.md", "cookie.txt", "密钥.dat", "Set-Cookie.ini"] {
            #expect(ProjectEditRiskPolicy.target(path) == .blocked, "\(path)")
            #expect(ProjectEditRiskPolicy.risk([summary, item(nil, "{}", name: path)]) == .blocked, "\(path)")
        }
        for path in ["src/Tokenizer.swift", "docs/secretary.md", "诊断.md", "diagnosis.md", "reading/weekly.py", "tests/test_weekly.py"] {
            #expect(ProjectEditRiskPolicy.target(path) == .ordinary, "\(path)")
        }
    }

    @Test func directGrantStillWaitsBeforeCreatingBuildInputs() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let names = ["Directory.Build.targets", "Directory.Build.props", "CMakePresets.json", "composer.json",
                     "build.xml", "BUILD.bazel"]
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, names))
        let commands = try names.map { try tool.edit($0, "{}", new: true) }
        await #expect(throws: ApprovalWait.self) { try await tool.execute(commands) }
        let waiting = try await tool.batch()
        #expect(waiting.selected == nil && waiting.receipts.isEmpty)
        #expect(waiting.plan.items.map(\.name) == names)
        let denied = try await tool.batch(.init(id: waiting.plan.id, fingerprint: waiting.plan.fingerprint,
                                                sequence: 1, selected: []))
        #expect(denied.receipts.isEmpty && denied.plan.items.allSatisfy { $0.status == .denied })
        for name in names {
            #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: name).path))
        }
    }
}
