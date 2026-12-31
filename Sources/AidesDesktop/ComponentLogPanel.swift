import AidesCore
import SwiftUI

struct ComponentLogPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    let navigate: (String) -> Bool
    @Environment(\.desktopPalette) private var palette
    @Environment(\.dashboardWidgetSize) private var widgetSize
    @Environment(\.dashboardWidgetPresentation) private var widgetPresentation
    @Environment(\.dashboardWidgetTitle) private var widgetTitle
    private var hostLabel: String { workspace.deviceLabel(workspace.files.board.host) }
    @ViewState var reader = ComponentLogReader()
    @ViewState private var onScreen = false
    @ViewState private var inViewport = false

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
        guard connected, !workspace.isLocalMode, workspace.componentAccountChannel == .remote,
              let session = ChatSession(workspace), let target = workspace.files.board.host,
              ComponentLogSession(client: client, binding: binding, visible: onScreen && inViewport,
                                  localHost: false, pairedRead: true) != nil else { return nil }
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
        Text(verbatim: alias).desktopUIFont(.title2, weight: .semibold)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
    }

    var body: some View {
        let active = session
        let token = reader.ticket
        Group {
            if widget {
                logWidget(active)
            } else {
                logView(active)
            }
        }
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

    private func logWidget(_ active: ComponentLogSession?) -> some View {
        let consent = active == nil ? pairedRead : nil
        let model = Self.widgetFace(
            title: widgetTitle ?? alias, size: widgetSize, presentation: widgetPresentation, messages: messages,
            binding: binding, reader: reader, active: active, connected: connected,
            consentHost: consent == nil ? nil : hostLabel
        )
        return WidgetFace(model: model, open: openView(active)) {
            ComponentSourceButton(workspace: workspace, client: client, binding: binding, deviceLabel: hostLabel)
            if let consent {
                let prompt = L10n.text("View redacted logs on this device")
                Button(L10n.text("View here")) {
                    guard consent == pairedRead else { return }
                    approved = consent
                }
                .desktopUIFont(.callout, weight: .medium)
                .foregroundStyle(palette.link)
                .help(prompt).accessibilityLabel(prompt).accessibilityIdentifier("logs-paired-read")
            } else {
                Button { reader.reset(session) } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                        .frame(minWidth: 20, minHeight: 20).contentShape(.rect)
                }
                .help(L10n.text("Reload")).disabled(active == nil || reader.busy)
                .accessibilityIdentifier("log-reload")
            }
        }
    }

    private func openView(_ active: ComponentLogSession?) -> (() -> Void)? {
        guard let active, reader.session == active, let target = reader.page?.content["target"]?.stringValue,
              client.pageDestination(target, from: binding) != nil else { return nil }
        return {
            guard session == active, reader.session == active,
                  reader.page?.content["target"]?.stringValue == target,
                  client.pageDestination(target, from: binding) != nil else { return }
            _ = navigate(target)
        }
    }

    static func widgetFace(title: String, size: WidgetGridSize, presentation: WidgetPresentation?,
                           messages: ComponentCopy, binding: ComponentJSON, reader: ComponentLogReader,
                           active: ComponentLogSession?, connected: Bool, consentHost: String?) -> WidgetFaceModel {
        func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
            WidgetFaceModel(title: title, size: size, state: state, message: message, presentation: presentation, language: messages.controlLanguage)
        }
        guard connected else { return status(.offline, L10n.text("Check the workspace connection.", language: messages.controlLanguage)) }
        if let consentHost {
            return status(.setup, L10n.text("Redacted logs from", language: messages.controlLanguage) + "\n" + consentHost)
        }
        guard binding["connector"] != nil else { return status(.empty, messages.message("widget.empty")) }
        guard let active, active.widget else { return status(.denied, L10n.text("Check the binding", language: messages.controlLanguage)) }
        guard reader.failure == nil else { return status(.error, messages.message("widget.error")) }
        // Check the lease before reading the summary, even in the frame before onChange resets it.
        guard reader.session == active, reader.page != nil else { return status(.loading) }
        guard let row = reader.summary?.items("items").first,
              let count = row["errors"]?.intValue, let timestamp = row["asOf"]?.stringValue,
              let window = try? ComponentLogReader.window(in: binding) else {
            return status(.error, messages.message("widget.error"))
        }
        let windowLabel = messages.message("ui.log.window") ?? L10n.text("Recent lines", language: messages.controlLanguage)
        let timeLabel = messages.message("widget.time") ?? L10n.text("Sampled at (UTC)", language: messages.controlLanguage)
        let limit = presentation?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
        // The reader has already normalized the sample to a UTC ISO 8601 instant.
        let sample = String(timestamp.prefix(16)).replacingOccurrences(of: "T", with: " ") + "Z"
        let countLabel = limit == 1 ? L10n.text("Errors + fatal", language: messages.controlLanguage) :
            (messages.message("widget.count") ?? L10n.text("Errors and fatal events", language: messages.controlLanguage))
        let context = limit == 1 ? sample : (limit == 2 ? "\(windowLabel) \(window)" : nil)
        return WidgetFaceModel(title: title, size: size, rows: [
            .init(title: countLabel, value: String(count), detail: context),
            .init(title: timeLabel, value: timestamp),
            .init(title: windowLabel, value: String(window))
        ], presentation: presentation, language: messages.controlLanguage)
    }

    private func logView(_ active: ComponentLogSession?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                heading
                if reader.busy { ProgressView().controlSize(.small) }
                ComponentSourceButton(workspace: workspace, client: client, binding: binding,
                                      deviceLabel: hostLabel)
                Button { reader.reset(session) } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly).help(L10n.text("Reload"))
                    .disabled(active == nil || reader.busy).accessibilityIdentifier("log-reload")
            }.buttonStyle(.plain)
            if let active {
                if let failure = reader.failure {
                    let message = failure == .unavailable ? messages.message("view.error")
                        : messages.message("ui.log." + failure.rawValue)
                    Text(verbatim: message ?? L10n.text("Check the binding", language: messages.controlLanguage)).foregroundStyle(DesktopWarning())
                        .fixedSize(horizontal: false, vertical: true)
                } else if reader.session == active, reader.page != nil {
                    Label(hostLabel, systemImage: workspace.serverDeviceSymbol)
                        .desktopUIFont(.callout)
                    ComponentLogControls(reader: reader, messages: messages, current: { session })
                        .environment(\.layoutDirection, messages.direction)
                }
            } else if onScreen && inViewport {
                if let pairedRead, pairedRead != approved {
                    Text(verbatim: hostLabel).desktopUIFont(.callout)
                    Button(L10n.text("View redacted logs on this device")) { approved = pairedRead }
                        .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("logs-paired-read")
                } else {
                    Text(!connected ? L10n.text("Check the workspace connection.", language: messages.controlLanguage) : L10n.text("Check the binding", language: messages.controlLanguage))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(.desktopFlat)
    }
}

extension ComponentCopy {
    /// The picker and the results share labels. Filter values remain the host’s exact codes.
    func logLevel(_ code: String) -> String {
        guard ComponentLogFilter.levels.contains(code) else { return "" }
        if let title = message("ui.log." + code) { return title }
        let language = controlLanguage
        switch code {
        case "all": return L10n.text("All levels", language: language)
        case "trace": return L10n.text("Trace", id: "component.log.trace", language: language)
        case "debug": return L10n.text("Debug", id: "component.log.debug", language: language)
        case "info": return L10n.text("Info", id: "component.log.info", language: language)
        case "warn": return L10n.text("Warn", id: "component.log.warn", language: language)
        case "error": return L10n.text("Error", id: "component.log.error", language: language)
        case "fatal": return L10n.text("Fatal", id: "component.log.fatal", language: language)
        default: return code
        }
    }
}

private struct ComponentLogControls: View {
    @Bindable var reader: ComponentLogReader
    let messages: ComponentCopy
    let current: () -> ComponentLogSession?
    @FocusState private var searching: Bool

    private func label(_ key: String, _ fallback: LocalizedText, id: String? = nil) -> String {
        messages.message("ui.log." + key) ?? L10n.text(fallback, id: id, language: messages.controlLanguage)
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
                if reader.loaded && !reader.busy && reader.rows.isEmpty {
                    Text(label("none", "No matches on this page")).foregroundStyle(DesktopSecondary())
                } else if !reader.rows.isEmpty {
                    ComponentLogRows(reader: reader, messages: messages, current: current)
                }
            }
        }.desktopUIFont(.body)
    }

    @ViewBuilder private var filePicker: some View {
        HStack {
            if reader.files.isEmpty {
                Text(label("empty", "No files available")).foregroundStyle(DesktopSecondary())
            } else {
                let title = label("choose", "Choose a log file")
                DesktopPicker(title, selection: $reader.selected, options:
                    [.init(nil, title)] + reader.files.map { .init($0.id, $0.name) }, showsLabel: false)
                    .accessibilityIdentifier("log-file")
            }
            if reader.offset > 0 {
                Button { reader.reset(current(), offset: reader.offset - 100) } label: {
                    Label(label("previousFiles", "Previous files"), systemImage: "chevron.backward")
                }.labelStyle(.iconOnly).help(label("previousFiles", "Previous files"))
            }
            if let offset = reader.nextOffset {
                Button { reader.reset(current(), offset: offset) } label: {
                    Label(label("nextFiles", "Next files"), systemImage: "chevron.forward")
                }.labelStyle(.iconOnly).help(label("nextFiles", "Next files"))
            }
        }
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                    TextField(label("keyword", "Keyword"), text: $reader.filter.keyword)
                        .focused($searching).accessibilityLabel(label("keyword", "Keyword"))
                        .accessibilityIdentifier("log-keyword")
                    DesktopClearSearch(text: $reader.filter.keyword) { searching = true }
                }.desktopInput(.search)
                DesktopPicker(label("level", "Level"), selection: $reader.filter.level,
                              options: ComponentLogFilter.levels.map { level in
                    .init(level, messages.logLevel(level))
                }, showsLabel: false)
                .layoutPriority(1)
            }
            DisclosureGroup(label("filters", "More filters")) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField(label("source", "Source"), text: $reader.filter.source)
                        .desktopInput().accessibilityLabel(label("source", "Source"))
                    TextField(label("from", "From", id: "component.log.from"), text: $reader.filter.from)
                        .desktopInput().accessibilityLabel(label("from", "From", id: "component.log.from"))
                    TextField(label("to", "Through"), text: $reader.filter.to)
                        .desktopInput().accessibilityLabel(label("to", "Through"))
                    Text(messages.message("help.time") ?? "ISO 8601 (2026-01-01T08:00:00+08:00)")
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    Stepper(value: $reader.filter.limit, in: 1...100) {
                        let lines = messages.message("field.limit") ?? L10n.text("Lines", language: messages.controlLanguage)
                        NativePanelFact(lines, String(reader.filter.limit))
                    }
                }.padding(.top, 6)
            }
            if !reader.filter.valid {
                Text(L10n.text("Check the time range and keep each filter within 128 UTF-8 bytes.", language: messages.controlLanguage))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
        }
    }

    private var controls: some View {
        NativePanelActions { buttons }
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
                let lines = messages.message("result.lines") ?? L10n.text("Redacted lines", language: messages.controlLanguage)
                Text(lines).desktopUIFont(.headline)
                Spacer()
                let top = messages.message("ui.log.top") ?? L10n.text("Scroll to top", language: messages.controlLanguage)
                Button {
                    if reader.following { reader.pause() }
                    if let row = reader.rows.first { scroll.scrollTo(row.id, anchor: .top) }
                } label: { Label(top, systemImage: "arrow.up.to.line") }
                    .help(top).accessibilityIdentifier("log-top")
                let bottom = messages.message("ui.log.bottom") ?? L10n.text("Scroll to bottom", language: messages.controlLanguage)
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
            let copied = messages.message("ui.log.copied") ?? L10n.text("Line reference copied", language: messages.controlLanguage)
            Label(copied, systemImage: "checkmark")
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
        let level = messages.logLevel(row.level)
        let line = messages.message("column.line").map { $0 + " " + String(row.line) }
            ?? L10n.text("Line \(row.line)", language: messages.controlLanguage)
        return VStack(alignment: .leading, spacing: 4) {
            Divider()
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: row.message).desktopCodeFont().fixedSize(horizontal: false, vertical: true)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if !level.isEmpty { Text(verbatim: level).desktopUIFont(.caption, weight: .medium) }
                        Text(verbatim: line)
                        if !row.time.isEmpty { Text(verbatim: row.time) }
                    }.desktopUIFont(.caption).foregroundStyle(detail).fixedSize(horizontal: false, vertical: true)
                    if !row.source.isEmpty {
                        Text(verbatim: row.source).desktopUIFont(.caption).foregroundStyle(detail)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                if row.canCopy {
                    let title = messages.message("ui.log.copy") ?? L10n.text("Copy line reference", language: messages.controlLanguage)
                    let id = row.id
                    Button { reader.copy(id, current: current()) } label: {
                        Label(title, systemImage: reader.copied == id ? "checkmark" : "doc.on.doc")
                    }.labelStyle(.iconOnly).buttonStyle(.desktopFlat).help(title)
                        .accessibilityLabel(title).accessibilityValue(line).accessibilityIdentifier("log-copy-" + String(row.line))
                }
            }
        }
    }
}
