import AidesCore
import SwiftUI

struct ChatCitation: Equatable {
    let key: String

    init?(_ block: MessageBlock) {
        guard block.kind == "citation", block.text == nil, block.artifact == nil,
              block.payload?.objectValue?.count == 1, let key = block.payload?["key"]?.stringValue,
              Self.validKey(key) else { return nil }
        self.key = key
    }

    static func validKey(_ key: String) -> Bool { key.wholeMatch(of: /R[1-9][0-9]{0,6}/) != nil }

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

    // The badge, its spoken title and the source panel share a display
    // number. Do not format host-issued handles or document locators.
    static func displayNumber(_ number: Int) -> String {
        number.formatted(.number.locale(L10n.locale).grouping(.never))
    }

    /// Keep the human-readable locator without exposing passage handles,
    /// operation digests, skill paths, filter strings or record IDs.
    static func caption(_ source: ContextCitation, language: AppLanguage = DesktopLocalization.shared.language) -> String {
        let location = source.location.position
        let safe = ComponentContentText.safe(source.label, multiline: false) && !source.label.isEmpty &&
            ModelContent.classify(source.label) != .credential
        let label = safe ? source.label : L10n.text("Source", language: language)
        switch source.kind {
        case .memory, .instruction:
            let version = source.location.version
            if source.kind == .instruction {
                return L10n.text("Standing instructions · Version \(version)\n\(label)",
                                 id: "citation.instruction", language: language)
            }
            return L10n.text("Confirmed memory · Version \(version)\n\(label)",
                             id: "citation.memory", language: language)
        case .history:
            // Match only the host's original markers. Keep its UTC day intact.
            guard safe else { return label }
            let role: String
            if label.hasPrefix("Earlier assistant") {
                role = L10n.text("Earlier assistant suggestion", id: "citation.history.assistant", language: language)
            } else if label.hasPrefix("Earlier user") {
                role = L10n.text("Your earlier message", id: "citation.history.user", language: language)
            } else { return label }
            if let date = label.firstMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2} UTC$/) {
                return L10n.text("\(role) · \(date.output)", id: "citation.history.dated", language: language)
            }
            return role
        case .reference:
            if safe, let pick = source.location.workspaceSource, let author = pick.messageAuthor,
               let parts = label.wholeMatch(of: /(User message|Assistant reply)(?: · chat group ([1-8]))?(?: · original order ([1-8])\/([2-8]))? · (full text|excerpt) · read-only/),
               (parts.1 == "User message") == (author == .user) {
                let who = author == .user
                    ? L10n.text("User message", id: "citation.chat.user", language: language)
                    : L10n.text("Assistant reply", id: "citation.chat.assistant", language: language)
                let extent = parts.5 == "excerpt"
                    ? L10n.text("Excerpt", id: "citation.chat.excerpt", language: language)
                    : L10n.text("Full text", id: "citation.chat.full", language: language)
                if let rank = parts.3, let count = parts.4, rank <= count {
                    if let group = parts.2 {
                        return L10n.text("Chat group \(group), \(who) (\(extent)), original order \(rank)/\(count)",
                                         id: "citation.chat.groupOrdered", language: language)
                    }
                    return L10n.text("\(who) (\(extent)), original order \(rank)/\(count)",
                                     id: "citation.chat.ordered", language: language)
                }
                if let group = parts.2 {
                    return L10n.text("Chat group \(group), \(who) (\(extent))",
                                     id: "citation.chat.group", language: language)
                }
                return L10n.text("\(who) (\(extent))", id: "citation.chat.single", language: language)
            }
        default: return label
        }
        if let match = location.wholeMatch(of: /(?:p\. ([1-9][0-9]{0,6}) )?L([1-9][0-9]{0,8})–([1-9][0-9]{0,8})(?: · OCR-[a-f0-9]{16})? · [1-9][0-9]{0,5}/) {
            let recognized = location.contains(" · OCR-")
            let suffix = " · " + location.replacingOccurrences(of: #" · OCR-[a-f0-9]{16} · "#, with:" · OCR · ", options:.regularExpression)
            let name = safe && label.hasSuffix(suffix) ? String(label.dropLast(suffix.count)) : label
            let range = match.2 == match.3 ? String(match.2) : "\(match.2)–\(match.3)"
            if let page = match.1 {
                return recognized
                    ? L10n.text("\(name)\np. \(page), L\(range) · OCR", id: "citation.page.ocr", language: language)
                    : L10n.text("\(name)\np. \(page), L\(range)", id: "citation.page.lines", language: language)
            }
            return recognized
                ? L10n.text("\(name)\nL\(range) · OCR", id: "citation.lines.ocr", language: language)
                : L10n.text("\(name)\nL\(range)", id: "citation.lines", language: language)
        }
        if let match = location.wholeMatch(of: /records:(?:rows|count|sum|group):([0-9]{1,8}):(?:[0-9]+|all|none)/),
           let column = Int(match.1) {
            return L10n.text("\(label)\nColumn \(column + 1)", id: "citation.column", language: language)
        }
        return label
    }
}

struct ChatCitationBlock: View {
    let context: ChatBlockContext

    // Valid references are grouped once at the end of the reply. A loose or
    // malformed marker has no authority to launch a source request.
    var body: some View { context.fallback }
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
    let entry: ChatCitationIndex.Entry
    var inline = false
    @ViewBuilder let label: () -> Label
    @Environment(\.chatSources) private var sources
    @ViewState private var opened: ChatSourceScope?

    var body: some View {
        let scope = ChatSourceScope(workspace, messageID)
        Group {
            if inline, let number = entry.number {
                label()
                    .environment(\.chatCitationMarker, ChatCitationMarker(
                        number: number, title: L10n.text("Source \(entry.title)", id: "citation.marker"),
                        open: { show(scope) }))
            } else {
                Button { show(scope) } label: { label() }
                    .desktopLink()
                    .help(L10n.text("Source details"))
                    .disabled(scope.session == nil)
            }
        }
        .preference(key: ChatOpenBlockKey.self, value: opened != nil)
        .managementFocusRestore(coveredBy: opened != nil)
        .sheet(isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } })) {
            if let opened {
                ChatSourcePanel(workspace: workspace, scope: opened, entry: entry, sources: sources)
                .managementSheetSize()
                .modalBackdropDismiss()
                .environment(\.chatCitationMarker, nil)
                .environment(\.chatMemoryEntry, nil)
            }
        }
        .onChange(of: scope) { opened = nil }
        .onChange(of: entry.id) { opened = nil }
        .onChange(of: entry.source.location) { opened = nil }
        .onDisappear { opened = nil }
    }

    private func show(_ scope: ChatSourceScope) {
        guard scope.session != nil, scope == ChatSourceScope(workspace, messageID),
              sources?.contains(entry, in: scope) == true else { return }
        opened = scope
    }
}

private struct ChatSourcePanel: View {
    let workspace: Workspace
    let scope: ChatSourceScope
    let entry: ChatCitationIndex.Entry
    let sources: ChatSources?
    @Environment(\.dismiss) private var dismiss
    @ViewState private var result: (ContextCitation, ChatSourceEvidence)?
    @ViewState private var readFailed = false
    @ViewState private var retry = 0

    private var current: Bool {
        scope.session != nil && scope == ChatSourceScope(workspace, scope.message) &&
            sources?.contains(entry, in: scope) == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let heading = entry.number.map { number in
                let display = ChatCitation.displayNumber(number)
                return L10n.text("Source details \(display)", id: "citation.details")
            }
            ReadingHeader(title: heading ?? L10n.text("Source details"), identifier: "chat-source-panel",
                          back: { dismiss() }) { dismiss() }
            if current, let (source, evidence) = result, (evidence.feed?.expires ?? .distantFuture) > .now {
                ScrollViewReader { reader in
                    ScrollView {
                        details(source, evidence)
                            .frame(maxWidth: 720, alignment: .leading)
                            .frame(maxWidth: .infinity)
                    }
                    .onAppear { if entry.excerpt != nil { reader.scrollTo("excerpt", anchor: .center) } }
                }
            } else if readFailed && current {
                Text(L10n.text("Couldn’t verify this source. Check access and the connection.")).foregroundStyle(.secondary)
                Button(L10n.text("Retry")) { retry += 1 }.buttonStyle(.desktopFlat)
            } else if !current {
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
        .onChange(of: current) { if !current { result = nil; dismiss() } }
        .onDisappear { result = nil }
    }

    @ViewBuilder private func details(_ source: ContextCitation, _ evidence: ChatSourceEvidence) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: ChatCitation.caption(source))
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
                Text(verbatim: L10n.text("Only the operation source is available. The operation was not repeated.",
                                         id: "citation.operation"))
                    .foregroundStyle(.secondary)
            } else {
                // Bring back native selection and local lookup, without
                // granting a new destination for a restricted source excerpt.
                if let passage = ChatSourceExcerpt(text: evidence.text, quote: entry.excerpt) {
                    if !passage.before.isEmpty { passageText(passage.before) }
                    passageText(passage.line)
                        .padding(8)
                        .background(palette.selection.background, in: .rect(cornerRadius: 6))
                        .accessibilityIdentifier("chat-source-excerpt")
                        .id("excerpt")
                    if !passage.after.isEmpty { passageText(passage.after) }
                } else {
                    passageText(evidence.text)
                }
            }
        }
    }

    @Environment(\.desktopPalette) private var palette

    private func passageText(_ text: String) -> some View {
        SelectionText(text, style: .content)
            .environment(\.selectionContext, nil)
            .environment(\.selectionSource, nil)
    }

    private func expire() {
        result = nil
        if scope == ChatSourceScope(workspace, scope.message) {
            let keys = sources?.index?.keys(for: entry) ?? [entry.id]
            workspace.sourceRevocations.record(scope, keys: keys)
        }
        dismiss()
    }

    private func load() async {
        readFailed = false
        do {
            guard current else { return }
            let client = try workspace.authenticated()
            let id = scope.message.uuidString
            let trace: ContextTrace = try await client.get(["context", "trace", id])
            guard current, !Task.isCancelled else { return }
            sources?.check(trace, in: scope)
            guard current else { dismiss(); return }
            guard let source = ChatCitation.resolve(entry.id, in: trace, referenceOnly: entry.number != nil),
                  ChatCitation.matches(source, expected: entry.source) else { expire(); return }
            let evidence: ChatSourceEvidence = try await client.get(["context", "source", id, source.id],
                query: [URLQueryItem(name: "display", value: "citation")])
            guard current, !Task.isCancelled else { return }
            let resolved: ContextCitation?
            if let actual = evidence.source {
                resolved = actual
            } else {
                // Older hosts returned text alone. Re-read the authorized
                // locator before allowing the result to become visible.
                let fresh: ContextTrace = try await client.get(["context", "trace", id])
                guard current, !Task.isCancelled else { return }
                sources?.check(fresh, in: scope)
                resolved = ChatCitation.resolve(entry.id, in: fresh, referenceOnly: entry.number != nil)
            }
            guard current, !Task.isCancelled else { return }
            guard let resolved, ChatCitation.matches(resolved, expected: source),
                  (evidence.feed?.expires ?? .distantFuture) > .now else { expire(); return }
            result = (source, evidence)
            if let feed = evidence.feed {
                while feed.expires > .now {
                    try await Task.sleep(for: .seconds(min(60, max(0, feed.expires.timeIntervalSinceNow))))
                }
                expire()
            }
        } catch ServerError.response(let status, _) where [401, 403, 404].contains(status) {
            if !Task.isCancelled, current { expire() }
        } catch {
            if !Task.isCancelled { result = nil; readFailed = true }
        }
    }
}

/// The host emits a plain, verified summary or an escaped quote. Rendering
/// the original characters keeps links, math and other quoted markup inert.
struct ChatCitedParagraph: View {
    let block: MessageBlock
    var canCopy: @MainActor () -> Bool = { true }
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        let metrics = ChatReadingMetrics(typography)
        let quoted = block.id.hasSuffix(":excerpt")
        let paragraph = ChatMarkdownDocument.Block(components: [], ancestors: quoted ? [.quote] : [])
        ChatMarkdownContainer(block: paragraph, metrics: metrics) {
            SelectionText(rich: AttributedString(block.fallback), headingSize: metrics.bodySize, weight: .regular,
                          lineHeight: metrics.bodyLineHeight, foreground: quoted ? palette.secondary.color : palette.text.color,
                          canCopy: canCopy)
                .fixedSize(horizontal: false, vertical: true)
        }
        .chatReadingSection(0)
    }
}
