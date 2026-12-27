import AidesCore
import AppKit
import SwiftUI

/// There are deliberately no command parameters accepted from messages.
/// Only authenticated task details below can open a command result.
struct ChatCommandBlock: View {
    let context: ChatBlockContext
    var body: some View { context.fallback }
}

struct ChatCommandProgress: View {
    let workspace: Workspace
    let task: RunSummary
    let entry: OperationDetail

    var body: some View {
        CommandResults(workspace: workspace, task: task, operation: entry.id, knownExit: entry.exitCode)
    }
}

struct ChatTerminalProgress: View {
    let workspace: Workspace
    let task: RunSummary

    var body: some View {
        CommandResults(workspace: workspace, task: task, operation: nil, knownExit: nil)
    }
}

private func commandText(_ english: String, _ chinese: String) -> String {
    DesktopLocalization.shared.language.resolved == .simplifiedChinese ? chinese : english
}

private struct CommandResults: View {
    let workspace: Workspace
    let task: RunSummary
    let operation: UUID?
    let knownExit: Int32?
    @ViewState private var displays: [CommandDisplay] = []
    @ViewState private var loaded: Scope?
    @ViewState private var copying: UUID?
    @ViewState private var unavailable = false
    @ViewState private var retry = 0

    private struct Scope: Equatable {
        let session: ChatSession
        let task: UUID
        let chat: UUID
        let operation: UUID?
        let revision: Int
        let attempt: Int
    }

    private var scope: Scope? {
        guard let session = ChatSession(workspace), let chat = task.chatID,
              workspace.state.chats.contains(where: { $0.id == chat && $0.archivedAt == nil }) else { return nil }
        return Scope(session: session, task: task.id, chat: chat, operation: operation, revision: workspace.state.revision, attempt: retry)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let knownExit, loaded != scope || displays.isEmpty {
                Text(commandText("Exit code \(knownExit)", "退出码 \(knownExit)"))
            }
            if let scope, loaded == scope {
                if unavailable {
                    Text(commandText("Couldn’t verify the output. It may have expired. Check access and the connection.",
                                     "无法核验输出，可能已过期。请检查权限与连接。"))
                    Button(commandText("Check output again", "重新核验输出")) { retry += 1 }
                        .desktopLink()
                } else if operation != nil && displays.isEmpty {
                    Text(commandText("Output unavailable or expired.", "输出不可用或已过期。"))
                        .foregroundStyle(.secondary)
                }
                ForEach(displays) { result in
                    CommandTranscript(result: result) { errorStream in
                        copy(result.id, errorStream: errorStream, for: scope)
                    }
                }
            }
        }
        .desktopUIFont(.callout)
        .privacySensitive()
        .textSelection(.disabled)
        .onDisappear { clear() }
        .task(id: scope) {
            clear()
            guard let expected = scope else { return }
            do {
                let rows = try await read(expected, operation: expected.operation, purpose: .display)
                guard !Task.isCancelled, expected == scope else { return }
                displays = rows.filter { $0.expiresAt > .now }
                loaded = expected
                while let expiry = displays.map(\.expiresAt).min() {
                    try await Task.sleep(for: .seconds(min(300, max(0, expiry.timeIntervalSinceNow))))
                    guard !Task.isCancelled, expected == scope else { return }
                    displays.removeAll { $0.expiresAt <= expiry }
                }
            } catch {
                guard !Task.isCancelled, expected == scope else { return }
                clear()
                unavailable = operation != nil
                loaded = expected
            }
        }
    }

    private func clear() {
        copying = nil
        unavailable = false
        displays.removeAll()
        loaded = nil
    }

    private func read(_ key: Scope, operation: UUID?, purpose: CommandDisplayRequest.Purpose) async throws -> [CommandDisplay] {
        let payload = CommandDisplayRequest(chatID: key.chat, operationID: operation, purpose: purpose)
        return try await workspace.authenticated().post(["tasks", key.task.uuidString, "commands"], body: payload)
    }

    private func copy(_ id: UUID, errorStream: Bool, for expected: Scope) {
        let ticket = UUID()
        copying = ticket
        Task {
            guard copying == ticket, loaded == expected, scope == expected else { return }
            let latest = try? await read(expected, operation: id, purpose: .copy)
            guard copying == ticket, loaded == expected, scope == expected else { return }
            copying = nil
            guard let row = latest?.first, row.id == id, row.expiresAt > .now,
                  displays.contains(where: { $0.id == id && $0.expiresAt > .now }) else {
                displays.removeAll { $0.id == id }
                unavailable = true
                return
            }
            let value = errorStream ? row.standardError ?? "" : row.output
            guard !value.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        }
    }
}

private struct CommandTranscript: View {
    let result: CommandDisplay
    let copy: (Bool) -> Void
    @ViewState private var query = ""
    @FocusState private var filtering: Bool

    private var program: String {
        switch result.program {
        case .macCheck: "check.sh (/bin/sh -eu)"
        case .linuxCheck: "check.sh"
        case .entries: "/bin/ls -1"
        case .location: "/bin/pwd"
        case .physicalLocation: "/bin/pwd -P"
        }
    }

    private var purpose: String {
        switch result.program {
        case .macCheck, .linuxCheck: commandText("Isolated project check", "隔离项目检查")
        case .entries: commandText("List visible entries", "列出可见项目")
        case .location, .physicalLocation: commandText("Check working folder", "检查工作目录")
        }
    }

    private var environment: String {
        result.program == .linuxCheck ? commandText("Linux VM", "Linux 虚拟机") :
            commandText("macOS sandbox", "macOS 沙盒")
    }

    private var status: String {
        switch result.outcome {
        case .exited:
            if let code = result.exitCode {
                return commandText("Exit code \(code)", "退出码 \(code)")
            }
            return commandText("No exit code", "无退出码")
        case .cancelled: return commandText("Cancelled", "已取消")
        case .timedOut: return commandText("Timed out", "已超时")
        case .limit: return commandText("Resource limit reached", "已达到资源上限")
        case .unavailable: return commandText("Command unavailable", "命令不可用")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: purpose).desktopUIFont(.headline)
            Text(verbatim: status).desktopUIFont(.body, weight: .medium)
            if result.redacted {
                Label(commandText("Sensitive or unsafe lines hidden.", "敏感或不安全的行已隐藏。"),
                      systemImage: "eye.slash")
            }
            if result.truncated {
                Label(commandText("Output truncated.", "输出已截断。"), systemImage: "exclamationmark.triangle")
            }
            if result.outcome == .exited {
                if result.program == .macCheck || result.program == .linuxCheck {
                    ChatTestResults(report: result.junit, operationID: result.id)
                }
                if result.output.isEmpty && (result.standardError ?? "").isEmpty {
                    Text(commandText("No visible output", "无可见输出")).foregroundStyle(.secondary)
                } else {
                    output
                }
            }
            DisclosureGroup(commandText("Command details", "命令详情")) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: environment)
                    Text(verbatim: program).desktopCodeFont()
                    Text(verbatim: "\(result.milliseconds) ms").monospacedDigit()
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var output: some View {
        DisclosureGroup(commandText("Command output", "命令输出")) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    TextField(commandText("Filter lines", "筛选输出行"), text: $query)
                        .focused($filtering)
                    DesktopClearSearch(text: $query) { filtering = true }
                }
                .desktopInput(.search)
                if let errors = result.standardError {
                    stream(result.output, label: commandText("Standard output", "标准输出"), error: false)
                    stream(errors, label: commandText("Standard error", "标准错误"), error: true)
                } else {
                    stream(result.output, label: commandText("Combined stdout and stderr", "标准输出和错误已合并"), error: false)
                }
            }
            .padding(.vertical, 6)
        }
    }

    private func stream(_ body: String, label: String, error: Bool) -> some View {
        let filtered = query.isEmpty ? body : body.components(separatedBy: "\n")
            .filter { $0.localizedCaseInsensitiveContains(query) }.joined(separator: "\n")
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: label).fontWeight(.medium)
                Spacer(minLength: 6)
                Button {
                    copy(error)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(DesktopIconButtonStyle())
                .disabled(body.isEmpty)
                .help(commandText("Copy full visible excerpt", "复制完整可见片段"))
                .accessibilityLabel(commandText("Copy \(label)", "复制\(label)"))
            }
            if filtered.isEmpty {
                Text(query.isEmpty ? commandText("No visible output", "无可见输出") : commandText("No matches", "无匹配项"))
                    .foregroundStyle(.secondary)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: filtered).desktopCodeFont().fixedSize()
                }
                .frame(minHeight: 40, maxHeight: 180, alignment: .leading)
            }
        }
    }
}
