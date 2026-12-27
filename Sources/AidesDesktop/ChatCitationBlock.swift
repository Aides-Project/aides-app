import AidesCore
import SwiftUI

struct ChatCitation: Equatable {
    let key: String

    init?(_ block: MessageBlock) {
        guard block.kind == "citation", block.text == nil, block.artifact == nil,
              block.payload?.objectValue?.count == 1, let key = block.payload?["key"]?.stringValue,
              key.wholeMatch(of: /R[1-9][0-9]{0,6}/) != nil else { return nil }
        self.key = key
    }

    static func resolve(_ key: String, in trace: ContextTrace, referenceOnly: Bool) -> ContextCitation? {
        let matches = trace.sources.filter { $0.id == key }
        guard matches.count == 1, let source = matches.first, source.kind != .progress,
              !referenceOnly || source.kind == .reference else { return nil }
        return source
    }

    static func matches(_ source: ContextCitation, expected: ContextCitation?) -> Bool {
        guard let expected else { return source.kind == .reference }
        return expected.id == source.id && expected.location == source.location && expected.kind == source.kind
    }

    /// Keep the human-readable locator without exposing passage handles,
    /// operation digests, skill paths, filter strings or record IDs.
    static func caption(_ source: ContextCitation, chinese: Bool) -> String {
        let location = source.location.position
        let label = ComponentContentText.safe(source.label, multiline: false) && !source.label.isEmpty
            ? source.label : (chinese ? "来源" : "Source")
        guard source.kind == .reference else { return label }
        if let match = location.wholeMatch(of: /(?:p\. ([1-9][0-9]{0,6}) )?L([1-9][0-9]{0,8})–([1-9][0-9]{0,8}) · [1-9][0-9]{0,5}/) {
            let suffix = " · " + location
            let name = label.hasSuffix(suffix) ? String(label.dropLast(suffix.count)) : label
            let page = match.1.map { chinese ? "第 \($0) 页" : "p. \($0), " } ?? ""
            let range = match.2 == match.3 ? String(match.2) : "\(match.2)–\(match.3)"
            let lines = chinese ? "第 \(range) 行" : "L\(range)"
            return name + "\n" + page + lines
        }
        if let match = location.wholeMatch(of: /records:(?:rows|count|sum|group):([0-9]{1,8}):(?:[0-9]+|all|none)/),
           let column = Int(match.1) {
            return label + (chinese ? "\n第 \(column + 1) 列" : "\nColumn \(column + 1)")
        }
        return label
    }
}

struct ChatCitationBlock: View {
    let context: ChatBlockContext

    var body: some View {
        if let citation = ChatCitation(context.block) {
            ChatSourceButton(workspace: context.workspace, messageID: context.message.id,
                             key: citation.key, source: nil) {
                Label(L10n.text("Source") + " " + citation.key.dropFirst(), systemImage: "quote.bubble")
                    .desktopUIFont(.callout, weight: .medium)
                    .padding(.vertical, 4)
                    .contentShape(.rect)
            }
            .disabled(!context.isCurrent)
            .accessibilityIdentifier("chat-source-marker")
        } else {
            context.fallback
        }
    }
}

struct ChatSourceScope: Hashable {
    let workspaceID: UUID?
    let session: ChatSession?
    let revision: Int
    let message: UUID

    @MainActor init(_ workspace: Workspace, _ messageID: UUID) {
        workspaceID = workspace.currentWorkspaceID
        session = ChatSession(workspace)
        revision = workspace.state.revision
        message = messageID
    }
}

struct ChatSourceButton<Label: View>: View {
    let workspace: Workspace
    let messageID: UUID
    let key: String
    let source: ContextCitation?
    @ViewBuilder let label: () -> Label
    @ViewState private var opened: ChatSourceScope?

    var body: some View {
        let scope = ChatSourceScope(workspace, messageID)
        Button {
            guard scope.session != nil else { return }
            opened = scope
        } label: { label() }
        .desktopLink()
        .help(L10n.text("Source details"))
        .disabled(scope.session == nil)
        .preference(key: ChatOpenBlockKey.self, value: opened != nil)
        .managementFocusRestore(coveredBy: opened != nil)
        .sheet(isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } })) {
            if let opened {
                ChatSourcePanel(workspace: workspace, scope: opened, key: key, expected: source)
                    .managementSheetSize()
            }
        }
        .onChange(of: scope) { opened = nil }
        .onChange(of: key) { opened = nil }
        .onChange(of: source?.location) { opened = nil }
        .onDisappear { opened = nil }
    }
}

private struct ChatSourcePanel: View {
    let workspace: Workspace
    let scope: ChatSourceScope
    let key: String
    let expected: ContextCitation?
    @Environment(\.dismiss) private var dismiss
    @ViewState private var result: (ContextCitation, ChatSourceEvidence)?
    @ViewState private var failed = false
    @ViewState private var readFailed = false
    @ViewState private var retry = 0

    private var current: Bool { scope.session != nil && scope == ChatSourceScope(workspace, scope.message) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ReadingHeader(title: L10n.text("Source details"), symbol: "quote.bubble",
                          identifier: "chat-source-panel") { dismiss() }
            if current, let (source, evidence) = result, (evidence.feed?.expires ?? .distantFuture) > .now {
                ScrollView {
                    details(source, evidence)
                        .frame(maxWidth: 720, alignment: .leading)
                        .frame(maxWidth: .infinity)
                }
            } else if readFailed && current {
                Text(ccText("Couldn’t verify this source. Check access and the connection.",
                            "无法核验此来源，请检查权限与连接。")).foregroundStyle(.secondary)
                Button(L10n.text("Retry")) { retry += 1 }.buttonStyle(.desktopFlat)
            } else if failed || !current {
                Text(L10n.text("This source is no longer available.")).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .desktopUIFont(.body)
        .padding(16)
        .privacySensitive()
        .accessibilityIdentifier("chat-source-panel")
        .task(id: retry) { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
            if let feed = result?.1.feed, feed.expires <= .now { expire() }
        }
        .onChange(of: current) { if !current { expire(); dismiss() } }
        .onDisappear { result = nil }
    }

    @ViewBuilder private func details(_ source: ContextCitation, _ evidence: ChatSourceEvidence) -> some View {
        let chinese = DesktopLocalization.shared.language.resolved == .simplifiedChinese
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: ChatCitation.caption(source, chinese: chinese))
                .desktopUIFont(.headline).fixedSize(horizontal: false, vertical: true)
            if let feed = evidence.feed, feed.expires > .now {
                SettingsActions {
                    Text(verbatim: "RSS")
                    Text(verbatim: feed.domain)
                }.foregroundStyle(.secondary)
                ForEach(Array(feed.articles.enumerated()), id: \.offset) { _, article in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: article.title).desktopContentFont()
                        SettingsActions {
                            if article.domain != feed.domain { Text(verbatim: article.domain) }
                            if let date = article.published {
                                Text(verbatim: date.formatted(.dateTime.locale(L10n.locale).year().month().day().hour().minute()))
                            }
                        }
                        .foregroundStyle(.secondary).desktopUIFont(.callout)
                    }
                }
            } else if source.location.position.hasPrefix("operation/") {
                Text(verbatim: chinese ? "仅提供本次操作来源，未重新执行操作。" :
                     "Only the operation source is available. The operation was not repeated.")
                    .foregroundStyle(.secondary)
            } else {
                // Bring back native selection and local lookup, without
                // granting a new destination for a restricted source excerpt.
                SelectionText(evidence.text, style: .content)
                    .environment(\.selectionContext, nil)
                    .environment(\.selectionSource, nil)
            }
        }
    }

    private func expire() {
        result = nil
        failed = true
    }

    private func load() async {
        readFailed = false
        do {
            guard current else { return }
            let client = try workspace.authenticated()
            let id = scope.message.uuidString
            let trace: ContextTrace = try await client.get(["context", "trace", id])
            guard current, !Task.isCancelled,
                  let source = ChatCitation.resolve(key, in: trace, referenceOnly: expected == nil),
                  ChatCitation.matches(source, expected: expected)
            else { expire(); return }
            let evidence: ChatSourceEvidence = try await client.get(["context", "source", id, source.id],
                query: [URLQueryItem(name: "display", value: "citation")])
            guard current, !Task.isCancelled else { return }
            guard (evidence.feed?.expires ?? .distantFuture) > .now else { expire(); return }
            result = (source, evidence)
            if let feed = evidence.feed {
                while feed.expires > .now {
                    try await Task.sleep(for: .seconds(min(60, max(0, feed.expires.timeIntervalSinceNow))))
                }
                expire()
            }
        } catch {
            if !Task.isCancelled { result = nil; readFailed = true }
        }
    }
}
