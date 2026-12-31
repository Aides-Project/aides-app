import AidesCore
import AppKit
import SwiftUI

/// There are deliberately no command parameters accepted from messages.
/// Only authenticated task details below can open a command result.
struct ChatCommandBlock: View {
    let context: ChatBlockContext
    var body: some View { context.fallback }
}

extension OperationPlan {
    func validCommandStatuses(_ details: OperationDetails) -> Bool {
        steps.allSatisfy { step in
            guard let code = step.exitCode else { return true }
            guard step.action == .validate, step.status == .verified else { return false }
            return details.entries.isEmpty || details.entries.first { $0.id == step.id }?.exitCode == code
        }
    }
}

struct ChatCommandProgress: View {
    let workspace: Workspace
    let task: RunSummary
    let plan: OperationPlan
    let step: OperationPlan.Step

    var body: some View {
        CommandResults(workspace: workspace, task: task,
                       context: CommandReadContext(workspaceID: plan.workspaceID, origin: plan.originMessageID,
                                                   attemptID: plan.attemptID, sequence: plan.sequence),
                       step: step)
    }
}

struct ChatTerminalProgress: View {
    let workspace: Workspace
    let task: RunSummary
    let event: TaskProgress

    var body: some View {
        CommandResults(workspace: workspace, task: task,
                       context: CommandReadContext(workspaceID: event.workspaceID, origin: event.originMessageID,
                                                   attemptID: event.attemptID, sequence: event.sequence),
                       step: nil)
    }
}

extension CommandDisplay {
    func isSummary(for step: OperationPlan.Step?, now: Date) -> Bool {
        guard captureID != nil, expiresAt > now, milliseconds >= 0,
              output.isEmpty, standardError == nil, junit?.cases == nil,
              (outcome == .exited) == (exitCode != nil) else { return false }
        guard let step else { return program != .macCheck && program != .linuxCheck && junit == nil }
        guard id == step.id, step.action == .validate, program == .macCheck || program == .linuxCheck,
              exitCode == step.exitCode else { return false }
        switch (step.status, outcome) {
        case (.verified, .exited), (.failed, .timedOut), (.failed, .limit),
             (.failed, .unavailable), (.unknown, .cancelled): return true
        default: return false
        }
    }

    func matchesCapture(_ summary: CommandDisplay, now: Date) -> Bool {
        id == summary.id && captureID != nil && captureID == summary.captureID &&
            expiresAt == summary.expiresAt && expiresAt > now && program == summary.program &&
            outcome == summary.outcome && exitCode == summary.exitCode && milliseconds == summary.milliseconds &&
            truncated == summary.truncated && redacted == summary.redacted && junit?.summary == summary.junit
    }
}

private struct CommandResults: View {
    let workspace: Workspace
    let task: RunSummary
    let context: CommandReadContext
    let step: OperationPlan.Step?
    @ViewState private var displays: [CommandDisplay] = []
    @ViewState private var loaded: Scope?
    @ViewState private var unavailable = false
    @ViewState private var retry = 0

    private struct Scope: Equatable {
        let session: ChatSession
        let task: UUID
        let chat: UUID
        let operation: UUID?
        let context: CommandReadContext
        let revision: Int
        let retry: Int
    }

    private var scope: Scope? {
        guard let session = ChatSession(workspace), let chat = task.chatID,
              context.workspaceID == workspace.currentWorkspaceID, context.sequence > 0,
              task.isReply(in: chat, to: context.origin),
              workspace.state.chats.contains(where: { $0.id == chat && $0.archivedAt == nil }) else { return nil }
        return Scope(session: session, task: task.id, chat: chat, operation: step?.id, context: context,
                     revision: workspace.state.revision, retry: retry)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let scope {
                if let code = step?.exitCode, loaded != scope || displays.isEmpty {
                    Label(L10n.text("Project check, exit code \(code)"),
                          systemImage: "terminal")
                }
                if loaded == scope {
                    if unavailable {
                        Text(L10n.text("Couldn’t verify the output. It may have expired. Check access and the connection."))
                        Button(L10n.text("Check output again")) { retry += 1 }
                            .desktopLink()
                    } else if step != nil && displays.isEmpty {
                        Text(L10n.text("Output unavailable or expired."))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(displays) { summary in
                        CommandTranscript(result: summary) { purpose in
                            try await detail(summary, expected: scope, purpose: purpose)
                        }
                        .id(summary.captureID)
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
                let rows = try await read(expected, operation: expected.operation, capture: nil, purpose: .summary)
                guard !Task.isCancelled, expected == scope else { return }
                guard (step == nil || rows.count == 1), Set(rows.map(\.id)).count == rows.count,
                      rows.allSatisfy({ $0.isSummary(for: step, now: .now) }) else {
                    throw ServerError.invalidResponse
                }
                displays = rows
                loaded = expected
                while let expiry = displays.map(\.expiresAt).min() {
                    try await Task.sleep(for: .seconds(min(300, max(0, expiry.timeIntervalSinceNow))))
                    guard !Task.isCancelled, expected == scope else { return }
                    displays.removeAll { $0.expiresAt <= expiry }
                }
            } catch {
                guard !Task.isCancelled, expected == scope else { return }
                clear()
                unavailable = step != nil
                loaded = expected
            }
        }
    }

    private func clear() {
        unavailable = false
        displays.removeAll()
        loaded = nil
    }

    private func read(_ key: Scope, operation: UUID?, capture: UUID?,
                      purpose: CommandDisplayRequest.Purpose) async throws -> [CommandDisplay] {
        let payload = CommandDisplayRequest(chatID: key.chat, operationID: operation, purpose: purpose,
                                            captureID: capture, context: key.context)
        return try await workspace.authenticated().post(["tasks", key.task.uuidString, "commands"], body: payload)
    }

    private func detail(_ summary: CommandDisplay, expected: Scope,
                        purpose: CommandDisplayRequest.Purpose) async throws -> CommandDisplay {
        func current() -> Bool {
            !Task.isCancelled && loaded == expected && scope == expected && summary.expiresAt > .now &&
                displays.contains { $0.captureID == summary.captureID && $0.id == summary.id }
        }
        guard current(), let capture = summary.captureID else { throw CancellationError() }
        do {
            let rows = try await read(expected, operation: summary.id, capture: capture, purpose: purpose)
            guard current() else { throw CancellationError() }
            guard rows.count == 1, let row = rows.first, row.matchesCapture(summary, now: .now),
                  purpose == .testCases ? (row.output.isEmpty && row.standardError == nil) : row.junit?.cases == nil
            else { throw ServerError.invalidResponse }
            return row
        } catch {
            if current() {
                displays.removeAll { $0.captureID == capture }
                unavailable = true
            }
            throw error
        }
    }
}

struct CommandTranscript: View {
    let result: CommandDisplay
    let fetch: @MainActor (CommandDisplayRequest.Purpose) async throws -> CommandDisplay
    @ViewState private var expanded = false

    private var program: String {
        switch result.program {
        case .macCheck: "check.sh (/bin/sh -eu)"
        case .linuxCheck: "check.sh"
        case .entries: "/bin/ls -1"
        case .location: "/bin/pwd"
        case .physicalLocation: "/bin/pwd -P"
        }
    }

    var purpose: String {
        switch result.program {
        case .macCheck, .linuxCheck: L10n.text("Isolated project check")
        case .entries: L10n.text("List visible entries")
        case .location, .physicalLocation: L10n.text("Check working folder")
        }
    }

    private var environment: String {
        result.program == .linuxCheck ? L10n.text("Linux VM") :
            L10n.text("macOS sandbox")
    }

    var status: String {
        switch result.outcome {
        case .exited:
            if let code = result.exitCode {
                return L10n.text("Exit code \(code)")
            }
            return L10n.text("No exit code")
        case .cancelled: return L10n.text("Cancelled")
        case .timedOut: return L10n.text("Timed out")
        case .limit: return L10n.text("Resource limit reached")
        case .unavailable: return L10n.text("Command unavailable")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { expanded.toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "terminal").frame(width: 16).accessibilityHidden(true)
                    Text(verbatim: purpose).fontWeight(.medium)
                    Spacer(minLength: 0)
                    Text(verbatim: status).monospacedDigit()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .desktopUIFont(.caption2).accessibilityHidden(true)
                }
                .fixedSize(horizontal: false, vertical: true)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("command-disclosure")
            .accessibilityLabel(purpose)
            .accessibilityValue(status)
            .accessibilityHint(expanded ? L10n.text("Hide command details") :
                                        L10n.text("Show command details"))
            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: program).desktopCodeFont()
                    HStack {
                        Text(verbatim: environment)
                        let duration = result.milliseconds.formatted(.number.locale(L10n.locale))
                        Text(verbatim: L10n.text("\(duration) ms", id: "command.milliseconds")).monospacedDigit()
                    }
                    if result.redacted {
                        Label(L10n.text("Sensitive or unsafe lines hidden."),
                              systemImage: "eye.slash")
                    }
                    if result.truncated {
                        Label(L10n.text("Output truncated."), systemImage: "exclamationmark.triangle")
                    }
                    if result.outcome == .exited {
                        CommandOutput(fetch: fetch)
                    }
                }
                .padding(.leading, 24)
            }
            if result.outcome == .exited, result.program == .macCheck || result.program == .linuxCheck {
                ChatTestResults(report: result.junit, operationID: result.id, loadCases: {
                    try await fetch(.testCases).junit
                }).id(result.captureID)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Created only while the command is open. Paths and other output are
/// inert, and only the explicit, separately authorized copy can export it.
private struct CommandOutput: View {
    let fetch: @MainActor (CommandDisplayRequest.Purpose) async throws -> CommandDisplay
    @ViewState private var result: CommandDisplay?
    @ViewState private var copying: UUID?
    @ViewState private var copyFailed = false
    @ViewState private var query = ""
    @FocusState private var filtering: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let result {
                if result.output.isEmpty && (result.standardError ?? "").isEmpty {
                    Text(L10n.text("No visible output")).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").accessibilityHidden(true)
                        TextField(L10n.text("Filter lines"), text: $query)
                            .focused($filtering)
                        DesktopClearSearch(text: $query) { filtering = true }
                    }
                    .desktopInput(.search)
                    if let errors = result.standardError {
                        stream(result.output, label: L10n.text("Standard output"), error: false)
                        stream(errors, label: L10n.text("Standard error"), error: true)
                    } else {
                        stream(result.output, label: L10n.text("Combined stdout and stderr"), error: false)
                    }
                    if copyFailed {
                        Text(L10n.text("Couldn’t copy this output."))
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task {
            let response = try? await fetch(.display)
            if !Task.isCancelled { result = response }
        }
        .onDisappear { result = nil; copying = nil; query = "" }
    }

    private func copy(_ error: Bool) {
        let ticket = UUID()
        copying = ticket
        copyFailed = false
        Task {
            guard copying == ticket else { return }
            let row = try? await fetch(.copy)
            guard copying == ticket else { return }
            copying = nil
            guard let row, let result, row.captureID == result.captureID, row.expiresAt > .now,
                  row.output.utf8.elementsEqual(result.output.utf8),
                  (row.standardError ?? "").utf8.elementsEqual((result.standardError ?? "").utf8) else {
                copyFailed = true
                return
            }
            let value = error ? row.standardError ?? "" : row.output
            guard !value.isEmpty else { return }
            NSPasteboard.general.clearContents()
            copyFailed = !NSPasteboard.general.setString(value, forType: .string)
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
                .help(L10n.text("Copy full visible excerpt"))
                .accessibilityLabel(L10n.text("Copy \(label)"))
            }
            if filtered.isEmpty {
                Text(query.isEmpty ? L10n.text("No visible output") : L10n.text("No matches"))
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
