import AidesCore
import SwiftUI

struct ComponentPhotosPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    var scroll: ScrollViewProxy? = nil
    @ViewState private var session: ComponentPhotoSession?
    @ViewState private var failed = false
    @ViewState private var reload = UUID()
    @ViewState private var showingSource = false

    private var connected: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition
    }

    private var target: UUID? {
        guard let id = binding["connector"],
              let source = client.bindings.first(where: { $0["id"] == id })?["apple"] else { return nil }
        return UUID(uuidString: source.text("device"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(verbatim: alias).desktopUIFont(.title2, weight: .semibold)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { showingSource.toggle() } label: {
                    Label(L10n.text("Source details"), systemImage: "info.circle")
                }.labelStyle(.iconOnly).help(L10n.text("Source details"))
                    .popover(isPresented: $showingSource) {
                        Text(verbatim: client.pagePresentation(binding).label)
                            .textSelection(.enabled).frame(width: 320, alignment: .leading).padding(16)
                    }
                Button { reset() } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly).help(L10n.text("Reload"))
                    .disabled(!connected || session?.busy == true || session?.waiting != nil)
            }.buttonStyle(.plain).id("photos-heading")
            if !connected {
                Text(L10n.text("Offline")).foregroundStyle(.secondary)
            } else if !workspace.state.devices.contains(where: { $0.id == target }) {
                Text(L10n.text("Device no longer paired")).foregroundStyle(DesktopWarning())
            } else if let session, session.current {
                if let source = AppleBindingSummary.label(session.connector, page: binding, deviceName: { id in
                    workspace.state.devices.contains(where: { $0.id == id }) ? workspace.deviceLabel(id) : nil
                }) {
                    Text(verbatim: source).desktopUIFont(.callout).foregroundStyle(.secondary).privacySensitive()
                }
                ComponentPhotosForm(workspace: workspace, session: session)
                    .onChange(of: session.selection?.id) { scroll?.scrollTo("photos-heading", anchor: .top) }
            } else if failed || session != nil {
                Text(L10n.text("Review required")).foregroundStyle(DesktopWarning())
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: connected ? reload : nil) {
            clear()
            guard connected, let device = workspace.deviceID, let target else { failed = connected; return }
            let epoch = client.epoch, reset = workspace.workspaceResetRevision
            do {
                let response = try await client.pageRequest("page", binding: binding)
                let item = client.installations.first { $0["id"] == binding["installation"] }
                let page = try ComponentPage(response["page"] ?? .null,
                    tables: item?["locales"]?.objectValue ?? [:], preferences: client.componentPreferences)
                try Task.checkCancellation()
                guard page.localized, epoch == client.epoch,
                      page.copy.tables["en"]?["ui.photos.selected"] != nil else { throw ComponentPage.Invalid.unsupported }
                session = try ComponentPhotoSession(client: client, binding: binding, page: page) { [workspace] in
                    workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
                    workspace.workspaceResetRevision == reset && workspace.deviceID == device &&
                    workspace.state.devices.contains(where: { $0.id == device }) &&
                    workspace.state.devices.contains(where: { $0.id == target })
                }
            } catch { if !Task.isCancelled { failed = true } }
        }
        .onChange(of: workspace.workspaceResetRevision) { reset() }
        .onChange(of: workspace.deviceID) { reset() }
        .onChange(of: session?.current) { if $1 == false { session?.close() } }
        .onDisappear { clear() }
    }

    private func clear() {
        session?.close()
        session = nil
        failed = false
    }

    private func reset() {
        clear()
        reload = UUID()
    }
}

struct ComponentPhotosForm: View {
    typealias Action = ComponentPhotoAction
    let workspace: Workspace
    let session: ComponentPhotoSession
    @Environment(\.desktopTypography) private var typography
    @ViewState private var narrow = false

    private var locale: Locale { Locale(identifier: session.page.copy.languages.first ?? "en") }
    private func label(_ key: String) -> String { session.label(key) }
    private var columns: AnyLayout {
        narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) :
            AnyLayout(HStackLayout(alignment: .center, spacing: 12))
    }

    var body: some View {
        let breakpoint = max(520, typography.uiSize * 40)
        VStack(alignment: .leading, spacing: 14) {
            if session.busy { ProgressView().controlSize(.small) }
            if let message = session.message { Text(verbatim: message).foregroundStyle(DesktopWarning()) }
            if let receipt = session.receipt {
                Label(label(receipt), systemImage: receipt == "verified" ? "checkmark.circle" : "clock")
            }
            if let selected = session.selection {
                details(selected)
            } else {
                if session.permits(.pick) || session.permits(.file) {
                    columns {
                        if session.permits(.pick) { button(.pick).buttonStyle(.desktopFlatProminent) }
                        if session.permits(.file) { button(.file) }
                    }
                    hint("pickHint")
                }
                if session.permits(.list) {
                    Divider()
                    browser
                }
                if session.permits(.createalbum) {
                    Divider()
                    editor(.createalbum)
                }
            }
        }
        .disabled(session.locked)
        .buttonStyle(.desktopFlat)
        .desktopUIFont(.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
        .environment(\.layoutDirection, session.page.copy.direction)
        .environment(\.locale, locale)
        .environment(\.timeZone, ComponentPhotoDates.utc)
        .environment(\.calendar, ComponentPhotoDates.calendar)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .onGeometryChange(for: Bool.self) { $0.size.width < breakpoint } action: { narrow = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("component-photos")
        .sheet(isPresented: Binding(get: { session.waiting != nil }, set: { shown in
            if !shown, let pending = session.waiting { session.decide(pending, allow: false) }
        })) {
            if let pending = session.waiting {
                ComponentApprovalSheet(source: session.client.pagePresentation(session.binding).label,
                    summary: pending.text("summary"), detail: pending["review"],
                    devices: DecisionDevices(pending).labels(in: workspace, reviewing: true)) { choice in
                        session.decide(pending, allow: choice == true)
                    }.interactiveDismissDisabled()
                    .task { await session.pickup(pending) }
            }
        }
    }

    private func hint(_ key: String) -> some View {
        Text(verbatim: label(key)).desktopUIFont(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func button(_ action: Action) -> some View {
        Button(label(action.rawValue)) { session.perform(action) }
            .accessibilityIdentifier("component-photos-" + action.rawValue)
    }

    private func picker(_ key: WritableKeyPath<ComponentPhotoDates, Date>, title: String) -> some View {
        DatePicker(label(title), selection: Binding(get: { session.dates[keyPath: key] },
            set: { session.changeDate(key, to: $0) }), displayedComponents: [.date])
            .datePickerStyle(.compact).fixedSize().accessibilityLabel(label(title))
    }

    @ViewBuilder private var browser: some View {
        hint("albumHint")
        columns {
            picker(\.from, title: "from")
            picker(\.to, title: "to")
            button(.list).disabled(!session.dates.valid)
        }
        if !session.dates.valid {
            Text(verbatim: label("invalidDates")).foregroundStyle(DesktopWarning())
        }
        if session.listed {
            if session.rows.isEmpty { hint("empty") }
            if session.more || session.offset > 0 {
                columns {
                    Button(label("previous")) { session.perform(.list, start: session.offset - 20) }
                        .disabled(session.offset == 0)
                    Button(label("next")) { session.perform(.list, start: session.offset + 20) }
                        .disabled(!session.more)
                }
            }
            ForEach(Array(session.rows.enumerated()), id: \.element.id) { index, photo in
                Divider()
                Button { session.choose(photo) } label: {
                    HStack {
                        metadata(photo, position: session.offset + index + 1)
                        Image(systemName: "chevron.forward").accessibilityHidden(true)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint(label("select"))
            }
        }
    }

    private func metadata(_ item: ComponentPhoto, position: Int?) -> some View {
        let date = item.date?.formatted(Date.FormatStyle(date: .abbreviated, time: .standard,
            locale: locale, calendar: ComponentPhotoDates.calendar, timeZone: ComponentPhotoDates.utc))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                if let position {
                    Text(verbatim: "#\(position)").foregroundStyle(.secondary).monospacedDigit()
                }
                if let date {
                    Text(verbatim: date + " UTC").accessibilityLabel(label("date") + " " + date)
                } else {
                    Text(verbatim: label(item.source.rawValue + "Source"))
                }
            }.desktopUIFont(.headline)
            Text(verbatim: "\(item.width) × \(item.height) px")
                .accessibilityLabel("\(label("width")) \(item.width), \(label("height")) \(item.height)")
            hint(item.status.rawValue)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func details(_ item: ComponentPhoto) -> some View {
        columns {
            Text(verbatim: label("selected")).desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
            Button(label("clear")) { session.choose(nil) }.keyboardShortcut(.cancelAction)
        }
        metadata(item, position: session.rows.firstIndex(of: item).map { session.offset + $0 + 1 })
        if session.permits(.preview) || session.permits(.classify) {
            columns {
                if session.permits(.preview) { button(.preview).buttonStyle(.desktopFlatProminent) }
                if session.permits(.classify) { button(.classify) }
            }
        }
        if session.permits(.classify) { hint("classifyHint") }
        if let image = session.thumbnail {
            Image(image, scale: 1, label: Text(verbatim: label("previewAlt")))
                .resizable().scaledToFit().frame(maxWidth: 384, maxHeight: 384)
                .clipShape(.rect(cornerRadius: 8))
        }
        if let results = session.classifications {
            if results.isEmpty { hint("noLabels") }
            else {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                    GridRow {
                        Text(verbatim: label("label"))
                        Text(verbatim: label("confidence"))
                    }.desktopUIFont(.headline)
                    ForEach(results.indices, id: \.self) { index in
                        GridRow {
                            Text(verbatim: results[index].label)
                            Text(verbatim: results[index].confidence.formatted(.percent.precision(.fractionLength(0...1)).locale(locale)))
                                .monospacedDigit()
                        }.accessibilityElement(children: .combine)
                            .accessibilityLabel(results[index].label + " · " + label("confidence"))
                            .accessibilityValue(results[index].confidence.formatted(.percent.precision(.fractionLength(0...1)).locale(locale)))
                    }
                }
            }
        }
        if session.permits(.export) { Divider(); editor(.export) }
        if session.permits(.import) { Divider(); hint("importHint"); button(.import) }
        if session.permits(.addtoalbum) { Divider(); hint("addHint"); button(.addtoalbum) }
        if session.permits(.removefromalbum) { Divider(); hint("removeHint"); button(.removefromalbum) }
    }

    @ViewBuilder private func editor(_ action: Action) -> some View {
        let jpeg = action == .export
        let name = jpeg ? session.filename : session.albumName
        let title = label(jpeg ? "filename" : "albumName")
        let valid = Action.validName(name, jpeg: jpeg)
        hint(jpeg ? "exportHint" : "createHint")
        columns {
            TextField(title, text: Binding(get: { jpeg ? session.filename : session.albumName },
                                           set: { session.edit(action, name: $0) }))
                .desktopInput().accessibilityLabel(title)
                .onSubmit { session.perform(action) }
            button(action).disabled(!valid)
        }
        if !valid && !name.isEmpty {
            Text(verbatim: label(jpeg ? "invalidFilename" : "invalidAlbumName")).foregroundStyle(DesktopWarning())
        }
    }
}
