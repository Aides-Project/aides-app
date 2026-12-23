import AidesCore
import SwiftUI

struct ComponentLogPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    let navigate: (String) -> Bool
    // Host identity is trusted Aides copy, independent of the package language.
    private let localization = DesktopLocalization.shared
    private var hostLabel: String {
        let language = localization.language
        if host { return L10n.lookup("Workspace host", language: language) + " · " + L10n.lookup("This Mac", language: language) }
        return workspace.deviceLabel(workspace.files.board.host)
    }
    @ViewState var reader = ComponentLogReader()
    @ViewState private var onScreen = false
    @ViewState private var inViewport = false
    @ViewState private var showingSource = false

    private var widget: Bool { binding.text("kind") == "widget" }
    private var connected: Bool {
        workspace.isConnected && !workspace.hasPendingTransition && !workspace.isConnectionBusy &&
            workspace.connectionError == nil
    }
    private var host: Bool {
        workspace.isLocalMode && workspace.deviceID != nil && workspace.deviceID == workspace.files.board.host
    }
    /// Redacted rows are loaded only on explicit request from a paired device.
    /// Never broadcast log content just because a dashboard became visible.
    private struct PairedRead: Equatable {
        let session: ChatSession
        let epoch: UUID
        let target: UUID
        let binding: ComponentJSON
    }
    @ViewState private var approved: PairedRead?
    private var pairedRead: PairedRead? {
        guard !workspace.isLocalMode, workspace.componentAccountChannel == .remote,
              let session = ChatSession(workspace), let target = workspace.files.board.host else { return nil }
        return PairedRead(session:session,epoch:client.epoch,target:target,binding:binding)
    }
    private var session: ComponentLogSession? {
        ComponentLogSession(client: client, binding: binding, visible: onScreen && inViewport && connected,
                            localHost: host, pairedRead: approved != nil && pairedRead == approved)
    }
    private var messages: ComponentCopy {
        let package = client.installations.first { $0["id"] == binding["installation"] }
        return ComponentCopy(tables: package?["locales"]?.objectValue ?? [:], preferences: client.componentPreferences)
    }
    private var heading: some View {
        Text(verbatim: alias).desktopUIFont(widget ? .title3 : .title2, weight: .semibold)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
    }

    var body: some View {
        let active = session
        let token = reader.ticket
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if widget, let target = reader.page?.content["target"]?.stringValue,
                   client.pageDestination(target, from: binding) != nil {
                    Button { _ = navigate(target) } label: { heading }.help(L10n.text("Open view"))
                } else { heading }
                if reader.busy { ProgressView().controlSize(.small) }
                Button { showingSource.toggle() } label: {
                    Label(L10n.text("Source details"), systemImage: "info.circle")
                }.labelStyle(.iconOnly).help(L10n.text("Source details"))
                    .popover(isPresented: $showingSource) {
                        Text(verbatim: client.pagePresentation(binding).label)
                            .frame(width: 320, alignment: .leading).padding(16)
                    }
                Button { reader.reset(session) } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly).help(L10n.text("Reload"))
                    .disabled(active == nil || reader.busy).accessibilityIdentifier("log-reload")
            }.buttonStyle(.plain)
            if let active {
                if let failure = reader.failure {
                    let message = failure == .unavailable ? messages.message(widget ? "widget.error" : "view.error")
                        : messages.message("ui.log." + failure.rawValue)
                    Text(verbatim: message ?? L10n.text("Check the binding")).foregroundStyle(DesktopWarning())
                        .fixedSize(horizontal: false, vertical: true)
                } else if reader.session == active, reader.page != nil {
                    if widget, let row = reader.summary?.items("items").first,
                       let window = try? ComponentLogReader.window(in: binding) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: (messages.message("ui.log.window") ?? "Recent lines") + " · " + String(window))
                                .desktopUIFont(.callout)
                            Text(verbatim: row["errors"]?.printable ?? "").desktopUIFont(.largeTitle, weight: .semibold)
                            Text(messages.message("widget.count") ?? "Errors and fatal events").desktopUIFont(.body)
                            Text((messages.message("widget.time") ?? "Sampled at (UTC)") + " · " + row.text("asOf"))
                                .desktopUIFont(.caption).fixedSize(horizontal: false, vertical: true)
                        }.accessibilityElement(children: .combine)
                    } else if !widget {
                        Label(hostLabel, systemImage: "desktopcomputer")
                            .desktopUIFont(.callout)
                        ComponentLogControls(reader: reader, messages: messages, current: { session })
                            .environment(\.layoutDirection, messages.direction)
                    }
                }
            } else if onScreen && inViewport {
                if let pairedRead, pairedRead != approved {
                    Text(verbatim: hostLabel).desktopUIFont(.callout)
                    Button(L10n.text("View redacted logs on this device")) { approved = pairedRead }
                        .accessibilityIdentifier("logs-paired-read")
                } else {
                    Text(!connected ? L10n.text("Offline") : L10n.text("Check the binding"))
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(widget ? "log-summary" : "log-viewer")
        .background { MonitorWindowVisibility { onScreen = $0 }.allowsHitTesting(false).accessibilityHidden(true) }
        .onScrollVisibilityChange(threshold: 0.001) { inViewport = $0 }
        .onChange(of: active, initial: true) { _, next in reader.reset(next) }
        .task(id: token) {
            await reader.run(token, client: client, binding: binding, current: { session })
        }
        .onChange(of: pairedRead) { approved = nil }
        .onDisappear { approved = nil; reader.reset() }
    }
}

private struct ComponentLogControls: View {
    @Bindable var reader: ComponentLogReader
    let messages: ComponentCopy
    let current: () -> ComponentLogSession?
    @FocusState private var searching: Bool

    private func label(_ key: String, _ fallback: String) -> String {
        messages.message("ui.log." + key) ?? fallback
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            filePicker
            if !reader.files.isEmpty {
                filters
                controls
                if reader.partial {
                    Label(label("partial", "Some lines were skipped"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
                }
                if reader.loaded && reader.rows.isEmpty {
                    Text(label("none", "No matches on this page")).foregroundStyle(.secondary)
                } else if !reader.rows.isEmpty {
                    ComponentLogRows(reader: reader, messages: messages, current: current)
                }
            }
        }.desktopUIFont(.body)
    }

    @ViewBuilder private var filePicker: some View {
        HStack {
            if reader.files.isEmpty {
                Text(label("empty", "No files available")).foregroundStyle(.secondary)
            } else {
                let title = label("choose", "Choose a log file")
                Picker(title, selection: $reader.selected) {
                    Text(title).tag(UUID?.none)
                    ForEach(reader.files) { file in
                        Text(verbatim: file.name).tag(Optional(file.id))
                    }
                }.labelsHidden().desktopSelectionControl().accessibilityLabel(title)
                    .accessibilityIdentifier("log-file")
            }
            if reader.offset > 0 {
                Button { reader.reset(current(), offset: reader.offset - 100) } label: {
                    Label(label("previousFiles", "Previous files"), systemImage: "chevron.left")
                }.labelStyle(.iconOnly).help(label("previousFiles", "Previous files"))
            }
            if let offset = reader.nextOffset {
                Button { reader.reset(current(), offset: offset) } label: {
                    Label(label("nextFiles", "Next files"), systemImage: "chevron.right")
                }.labelStyle(.iconOnly).help(label("nextFiles", "Next files"))
            }
        }
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(label("keyword", "Keyword"), text: $reader.filter.keyword)
                        .focused($searching).accessibilityLabel(label("keyword", "Keyword"))
                        .accessibilityIdentifier("log-keyword")
                    DesktopClearSearch(text: $reader.filter.keyword) { searching = true }
                }.desktopInput(.search)
                Picker(label("level", "Level"), selection: $reader.filter.level) {
                    ForEach(ComponentLogFilter.levels, id: \.self) { level in
                        Text(label(level, level == "all" ? "All levels" : level.capitalized)).tag(level)
                    }
                }.labelsHidden().accessibilityLabel(label("level", "Level")).desktopSelectionControl().fixedSize()
            }
            DisclosureGroup(label("filters", "More filters")) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField(label("source", "Source"), text: $reader.filter.source)
                        .desktopInput().accessibilityLabel(label("source", "Source"))
                    TextField(label("from", "From"), text: $reader.filter.from)
                        .desktopInput().accessibilityLabel(label("from", "From"))
                    TextField(label("to", "Through"), text: $reader.filter.to)
                        .desktopInput().accessibilityLabel(label("to", "Through"))
                    Text(messages.message("help.time") ?? "ISO 8601 · 2026-01-01T08:00:00+08:00")
                        .desktopUIFont(.caption).foregroundStyle(.secondary)
                    Stepper(value: $reader.filter.limit, in: 1...100) {
                        Text((messages.message("field.limit") ?? "Lines") + " · " + String(reader.filter.limit))
                    }
                }.padding(.top, 6)
            }
            if !reader.filter.valid {
                Text(L10n.text("Check the time range and keep each filter within 128 UTF-8 bytes."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
        }
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack { buttons }.fixedSize()
            VStack(alignment: .leading) { buttons }
        }.buttonStyle(.desktopFlat)
    }

    @ViewBuilder private var buttons: some View {
        if !reader.following || reader.paused {
            Button(label("first", "Read from start")) { reader.start(.first) }
                .buttonStyle(.desktopFlatProminent).disabled(!reader.canRead).accessibilityIdentifier("log-first")
        }
        if reader.following && !reader.paused {
            Button { reader.pause() } label: { Label(label("pause", "Pause"), systemImage: "pause") }
                .accessibilityIdentifier("log-pause")
        } else if reader.paused {
            Button { reader.start(.resume) } label: {
                Label(label("resume", "Resume following"), systemImage: "play")
            }.accessibilityIdentifier("log-resume")
        } else {
            Button { reader.start(.tail) } label: {
                Label(label("tail", "Follow end"), systemImage: "arrow.down.to.line")
            }.disabled(!reader.canRead).accessibilityIdentifier("log-tail")
            if reader.more {
                Button(label("next", "Next page")) { reader.start(.next) }
                    .disabled(!reader.canRead).accessibilityIdentifier("log-next")
            }
        }
    }
}

private struct ComponentLogRows: View {
    @Environment(\.desktopPalette) private var palette
    private var detail: Color {
        palette.readable(palette.surface.mix(palette.text, 0.6), on: palette.surface,
                         target: palette.increased ? 7 : 5, minimumMix: 0).color
    }

    let reader: ComponentLogReader
    let messages: ComponentCopy
    let current: () -> ComponentLogSession?

    var body: some View {
        ScrollViewReader { scroll in
            HStack {
                Text(messages.message("result.lines") ?? "Redacted lines").desktopUIFont(.headline)
                Spacer()
                let top = messages.message("ui.log.top") ?? "Scroll to top"
                Button {
                    if reader.following { reader.pause() }
                    if let row = reader.rows.first { scroll.scrollTo(row.id, anchor: .top) }
                } label: { Label(top, systemImage: "arrow.up.to.line") }
                    .help(top).accessibilityIdentifier("log-top")
                let bottom = messages.message("ui.log.bottom") ?? "Scroll to bottom"
                Button {
                    if let row = reader.rows.last { scroll.scrollTo(row.id, anchor: .bottom) }
                } label: { Label(bottom, systemImage: "arrow.down.to.line") }
                    .help(bottom).accessibilityIdentifier("log-bottom")
            }.labelStyle(.iconOnly).buttonStyle(.desktopFlat)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(reader.rows) { row in
                        entry(row).id(row.id)
                    }
                }
                .padding(.trailing, 10)
            }
            .frame(height: 320)
            .onScrollPhaseChange { _, phase in
                if phase == .interacting && reader.following && !reader.paused { reader.pause() }
            }
            .onChange(of: reader.rows.last?.id, initial: true) {
                if reader.following, !reader.paused, let row = reader.rows.last {
                    scroll.scrollTo(row.id, anchor: .bottom)
                } else if !reader.following, let row = reader.rows.first {
                    scroll.scrollTo(row.id, anchor: .top)
                }
            }
        }
        if reader.copied != nil {
            Label(messages.message("ui.log.copied") ?? "Line reference copied", systemImage: "checkmark")
                .desktopUIFont(.callout)
        }
        if let hint = messages.message("ui.log.hint") {
            Text(hint).desktopUIFont(.caption).foregroundStyle(detail)
                .fixedSize(horizontal: false, vertical: true)
        }
        if reader.partial || reader.rows.contains(where: { $0.line == 0 }), let hint = messages.message("help.partial") {
            Text(hint).desktopUIFont(.caption).foregroundStyle(detail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func entry(_ row: ComponentLogReader.Row) -> some View {
        let level = ComponentLogFilter.levels.contains(row.level)
            ? messages.message("ui.log." + row.level) ?? row.level : ""
        let line = (messages.message("column.line") ?? "Line") + " " + String(row.line)
        let info = [line, level, row.time, row.source].filter { !$0.isEmpty }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 4) {
            Divider()
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: info).desktopUIFont(.caption, weight: .medium)
                        .foregroundStyle(detail).fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: row.message).desktopCodeFont().fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                if row.canCopy {
                    let title = messages.message("ui.log.copy") ?? "Copy line reference"
                    let id = row.id
                    Button { reader.copy(id, current: current()) } label: {
                        Label(title, systemImage: reader.copied == id ? "checkmark" : "doc.on.doc")
                    }.labelStyle(.iconOnly).buttonStyle(.desktopFlat).help(title)
                        .accessibilityLabel(title + " · " + line).accessibilityIdentifier("log-copy-" + String(row.line))
                }
            }
        }
    }
}
