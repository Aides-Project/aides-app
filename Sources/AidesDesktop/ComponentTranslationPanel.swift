import AidesCore
import AppKit
import SwiftUI

struct ComponentTranslationPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    var selectedText: String? = nil
    var selectionSource: ComponentJSON? = nil
    @ViewState private var opened = false
    @ViewState private var session: TranslationSession?
    @ViewState private var failure: String?
    @ViewState private var reload = UUID()

    private var connected: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Text(verbatim:alias).desktopUIFont(.title2, weight:.semibold)
                    .frame(maxWidth:.infinity,alignment:.leading)
                ComponentSourceButton(workspace: workspace, client: client, binding: binding)
            }
            if !connected {
                Text(L10n.text("Offline")).foregroundStyle(DesktopSecondary())
            } else if let session, session.current {
                ComponentTranslationForm(session:session, devices: approvalDevices(session),
                    target: session.appleDevice.map { workspace.deviceLabel($0) })
                    .preference(key: SettingsDraftKey.self, value: (session.saved == nil && session.draft.text != (selectedText ?? "")) ||
                        session.draft.terms.contains { !$0.source.isEmpty || !$0.target.isEmpty })
                    .preference(key: SettingsBusyKey.self, value: session.busy || session.waiting != nil)
            } else if failure != nil || session != nil {
                Text(failure ?? L10n.text("Permission denied.")).foregroundStyle(DesktopWarning())
                Button(L10n.text("Reload")) { reload = UUID() }.buttonStyle(.desktopFlat)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: connected ? reload : nil) {
            let selection = opened ? nil : selectedText
            opened = true
            clear()
            guard connected else { return }
            let epoch = client.epoch
            let revision = workspace.workspaceResetRevision
            let device = workspace.deviceID
            do {
                let response = try await client.pageRequest("page",binding:binding)
                try Task.checkCancellation()
                let item = client.installations.first { $0["id"] == binding["installation"] }
                let page = try ComponentPage(response["page"] ?? .null,
                    tables:item?["locales"]?.objectValue ?? [:], preferences:client.componentPreferences)
                guard page.localized, page.sources.isEmpty, page.copy.tables["en"]?["ui.translator.scope"] != nil,
                      client.epoch == epoch, client.usesTranslation(binding) else { throw ComponentPage.Invalid.unsupported }
                let next = TranslationSession(client:client,binding:binding,page:page,selectionSource:selectionSource,app:{ [workspace] in workspace.state },
                    connected:{ [workspace] in
                        workspace.workspaceResetRevision == revision && workspace.deviceID == device &&
                        workspace.isConnected && !workspace.hasPendingTransition && workspace.connectionError == nil
                    })
                guard next.current, next.allowsText || next.allowsDocument else {
                    throw ComponentPagePresentation.ReviewRequired()
                }
                if let selection {
                    guard next.allowsText else { throw ComponentPagePresentation.ReviewRequired() }
                    next.prefill(selection)
                }
                session = next
            } catch {
                if !Task.isCancelled { failure = L10n.error(error.localizedDescription) }
            }
        }
        .onChange(of:session?.current) { if session?.current == false { session?.close() } }
        .onChange(of:binding) { clear(); reload = UUID() }
        .onChange(of:workspace.workspaceResetRevision) { clear(); reload = UUID() }
        .onChange(of:workspace.deviceID) { clear(); reload = UUID() }
        .onDisappear { clear() }
    }

    private func approvalDevices(_ session: TranslationSession) -> [String] {
        if let review = session.waiting {
            return DecisionDevices(review).labels(in: workspace, reviewing: true)
        }
        return DecisionDevices.localReview(in: workspace)
    }

    private func clear() {
        session?.close()
        session = nil
        failure = nil
    }
}

struct ComponentTranslationForm: View {
    @Bindable var session: TranslationSession
    var devices: [String] = []
    var target: String? = nil
    @Environment(\.desktopTypography) private var typography
    @ViewState private var document = false
    @ViewState private var discard = false
    @ViewState private var narrow = false
    @ViewState private var pageIndex = 0
    private let pageSize = 24

    private func label(_ key: String) -> String { session.label(key) }
    private var draft: TranslationDraft { session.draft }
    private var columns: AnyLayout {
        narrow ? AnyLayout(VStackLayout(alignment:.leading,spacing:8)) :
            AnyLayout(HStackLayout(alignment:.top,spacing:14))
    }
    private var locked: Bool { session.busy || session.uncertain }
    private var mode: Binding<Bool> {
        Binding(get:{ document },set:{ value in
            guard document != value else { return }
            document = value
            session.clearSegments()
            session.draft.file = nil
            if !value { session.draft.segments = TranslationSegment.lines(draft.text) }
            pageIndex = 0
        })
    }
    var body: some View {
        let breakpoint = max(470,typography.uiSize * 33)
        VStack(alignment:.leading,spacing:14) {
            if let note = session.page.copy.message("guide.privacy") {
                Text(verbatim:note).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if let result = session.result {
                comparison(result)
            } else {
                VStack(alignment:.leading,spacing:12) {
                    Picker(label("input"),selection:mode) {
                        Text(label("text")).tag(false).disabled(!session.allowsText)
                        Text(label("file")).tag(true).disabled(!session.allowsDocument)
                    }.pickerStyle(.segmented).labelsHidden().frame(maxWidth:360).accessibilityLabel(label("input"))
                    if document { files } else { editor }
                    if !draft.segments.isEmpty { selection }
                    Divider()
                    preferences
                }.disabled(locked)
            }
            if let message = session.message {
                Text(verbatim:message).foregroundStyle(DesktopWarning()).textSelection(.enabled)
            }
            if session.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(label("busy"))
                    if !session.saving {
                        Button(label("cancel")) { session.cancel() }.buttonStyle(.desktopFlat)
                            .keyboardShortcut(.cancelAction).disabled(session.stopping)
                    }
                }
            } else if session.result == nil || session.result?.retry.isEmpty == false {
                send
            }
        }
        .desktopUIFont(.body)
        .frame(maxWidth:.infinity,alignment:.leading)
        .onGeometryChange(for:Bool.self) { proxy in
            proxy.size.width < breakpoint
        } action: { narrow = $0 }
        .onAppear { if !session.allowsText { document = true } }
        .environment(\.layoutDirection,session.page.copy.direction)
        .environment(\.locale,Locale(identifier:session.page.copy.languages.first ?? "en"))
        .environment(\.openURL,OpenURLAction { _ in .discarded })
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("component-translation")
        .sheet(isPresented:Binding(get:{ session.waiting != nil },set:{ showing in
            if !showing, let item = session.waiting { session.decide(item,allow:false) }
        })) {
            if let review = session.waiting {
                ComponentApprovalSheet(source:session.client.pagePresentation(session.binding).label,
                    summary:review.text("summary"),detail:review["review"], devices: devices) {
                    session.decide(review,allow:$0 == true)
                }.interactiveDismissDisabled()
                 .task { await session.pickup(review) }
            }
        }
        .alert(label("discard"),isPresented:$discard) {
            Button(label("cancel"),role:.cancel) {}
            Button(label("reset"),role:.destructive) {
                guard session.current, !locked, session.waiting == nil else { return }
                session.result = nil
                session.message = nil
                session.saved = nil
                session.outputName = ""
            }
        } message: {
            Text(L10n.text("This clears the current result, status and output name. Your source text and saved files are kept."))
        }
    }

    private var editor: some View {
        VStack(alignment:.leading,spacing:6) {
            Text(label("input")).desktopUIFont(.headline)
            TextEditor(text:Binding(get:{ draft.text },set:{ value in
                session.draft.text = value
                session.clearSegments()
                session.draft.segments = TranslationSegment.lines(value)
                pageIndex = 0
            })).desktopContentFont().scrollContentBackground(.hidden)
                .frame(height:max(100,typography.contentSize * 5)).desktopInput(.multiline)
                .accessibilityLabel(label("input")).accessibilityIdentifier("translation-source")
        }
    }

    @ViewBuilder private var files: some View {
        if let note = session.page.copy.message("guide.copy") {
            Text(verbatim:note).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        columns {
            Button(label("list")) { session.browse(0) }.buttonStyle(.desktopFlat)
            if session.offset > 0 {
                Button(label("previous")) { session.browse(max(0,session.offset-100)) }.buttonStyle(.desktopFlat)
            }
            if let listing = session.listing, listing.flag("more"), let next = listing["offset"]?.intValue {
                Button(label("next")) { session.browse(next) }.buttonStyle(.desktopFlat)
            }
        }
        if !session.busy && session.message == nil && session.listing != nil && session.files.isEmpty { Text(label("empty")).foregroundStyle(DesktopSecondary()) }
        if !session.files.isEmpty {
            let file = Binding(get: { draft.file?.text("handle") ?? "" }, set: { token in
                session.clearSegments()
                session.draft.file = session.files.first { $0.text("handle") == token }
                pageIndex = 0
            })
            DesktopPicker(label("choose"), selection: file,
                          options: [.init("", label("choose"))] + session.files.map {
                              DesktopOption($0.text("handle"), $0.fieldName)
                          }, showsLabel: false)
            if draft.format == "pdf" {
                field("pages",$session.draft.pages,prompt:"1,2").onChange(of:draft.pages) { session.clearSegments() }
                Text(label("pdf")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            Button(label("inspect")) { pageIndex = 0; session.inspect() }.buttonStyle(.desktopFlat)
                .disabled(draft.file == nil || (draft.format == "pdf" && draft.pageNumbers == nil) ||
                          !session.permits("inspect-" + draft.format))
        }
    }

    @ViewBuilder private var selection: some View {
        let rows = draft.segments
        let selected = draft.selection
        let separators = session.engine == .apple ? max(selected.count - 1, 0) : 0
        let bytes = selected.reduce(separators) { $0 + $1.source.utf8.count }
        let characters = selected.reduce(0) { $0 + $1.source.count }
        let matches = selected.count == rows.count
        columns {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 125), alignment: .leading)], alignment: .leading) {
                Text(verbatim: "\(label("segments")) \(selected.count)/32")
                Text(verbatim: "\(label("characters")) \(characters)")
                Text(verbatim: "\(bytes)/12288 B")
            }
            .desktopUIFont(.callout,weight:.medium).monospacedDigit().frame(maxWidth:.infinity,alignment:.leading)
            Button(label(matches || rows.count > 32 ? "clear" : "select")) {
                session.draft.selected = matches || rows.count > 32 ? [] : Set(rows.map(\.id))
            }.buttonStyle(.desktopFlat).disabled(rows.count > 32 && selected.isEmpty)
        }
        ForEach(rows.dropFirst(pageIndex * pageSize).prefix(pageSize)) { unit in
            let checked = draft.selected.contains(unit.id)
            Toggle(isOn:Binding(get:{ session.draft.selected.contains(unit.id) },set:{ value in
                if value { session.draft.selected.insert(unit.id) } else { session.draft.selected.remove(unit.id) }
            })) {
                HStack(alignment:.firstTextBaseline) {
                    Text(verbatim:unit.id).desktopCodeFont().foregroundStyle(DesktopSecondary())
                    Text(verbatim:unit.source).desktopContentFont().fixedSize(horizontal:false,vertical:true)
                        .frame(maxWidth:.infinity,alignment:.leading)
                }
            }.toggleStyle(.checkbox).disabled(!checked && selected.count >= 32)
        }
        if rows.count > pageSize {
            HStack {
                Button(label("previous")) { pageIndex -= 1 }.disabled(pageIndex == 0)
                Text(verbatim:"\(pageIndex + 1) / \((rows.count + pageSize - 1) / pageSize)")
                Button(label("next")) { pageIndex += 1 }.disabled((pageIndex+1)*pageSize >= rows.count)
            }.buttonStyle(.desktopFlat)
        }
    }

    private func field(_ key: String, _ value: Binding<String>, prompt: String = "") -> some View {
        VStack(alignment:.leading,spacing:5) {
            Text(label(key)).desktopUIFont(.callout)
            TextField("",text:value,prompt:Text(verbatim:prompt)).desktopInput().accessibilityLabel(label(key))
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    @ViewBuilder private var preferences: some View {
        if session.hasEnginePicker {
            let selection = Binding(get: { session.engine }, set: { session.choose($0) })
            let engines = TranslationSession.Engine.allCases.map { engine in
                let disabled = (engine == .cloudAI && !session.permitsCloudSelection) ||
                    (engine == .apple ? !session.allowsApple :
                        !session.permits(document ? "translate-file" : "translate-text"))
                return DesktopOption(Optional(engine), label(engine.rawValue), disabled: disabled)
            }
            DesktopPicker(label("engine"), selection: selection,
                          options: [.init(nil, label("pickEngine"))] + engines)
                .accessibilityIdentifier("translation-engine")
            if !session.allowsApple {
                Text(label("appleUnavailable")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
        if session.engine == .apple {
            appleSource
            columns {
                DesktopEditableField(label("appleSource"), text: $session.draft.source, placeholder: "en, fr…")
                DesktopEditableField(label("target"), text: $session.draft.target, placeholder: "zh-Hans, en, fr…")
            }
            appleControls
        } else if !session.hasEnginePicker || session.engine != nil {
            columns {
                DesktopEditableField(label("source"), text: $session.draft.source, placeholder: "auto")
                DesktopEditableField(label("target"), text: $session.draft.target, placeholder: "zh-Hans, en, fr…")
            }
            columns {
                DesktopPicker(label("tone"), selection: $session.draft.tone,
                              options: ["neutral", "formal", "casual"].map { DesktopOption($0, label($0)) })
                Stepper("\(label("limit")) \(draft.limit)",value:$session.draft.limit,in:128...4096,step:128)
            }
            glossary
            modelPicker
        }
    }

    private var appleSource: some View {
        Text(verbatim: [label("apple"), target].compactMap { $0 }.joined(separator: "\n"))
            .desktopUIFont(.callout, weight: .medium)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var appleControls: some View {
        Button(label("appleCheck")) { session.checkLanguages() }.buttonStyle(.desktopFlat)
            .disabled(session.languages == nil || !session.allowsApple)
            .accessibilityIdentifier("translation-availability")
        switch session.availability {
        case .installed:
            Label(label("appleInstalled"), systemImage: "checkmark.circle").desktopUIFont(.callout)
        case .supported:
            Text(label("appleMissing")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if session.permits("download") {
                Button(label("appleDownload")) { session.checkLanguages(download: true) }
                    .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("translation-download")
            } else {
                Text(L10n.text("Permission denied.")).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
        case .unsupported:
            Text(label("appleUnsupported")).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        case nil:
            EmptyView()
        }
    }

    private var glossary: some View {
        DisclosureGroup(label("glossary")) {
            ForEach($session.draft.terms) { $term in
                columns {
                    DesktopEditableField(label("term"), text: $term.source)
                    DesktopEditableField(label("replacement"), text: $term.target)
                    Button(label("remove")) { session.draft.terms.removeAll { $0.id == term.id } }
                        .buttonStyle(.desktopFlat)
                }
            }
            Button(label("add")) { session.draft.terms.append(.init()) }.buttonStyle(.desktopFlat)
                .disabled(draft.terms.count >= 32)
        }
    }

    private func modelLabel(_ model: ModelProfile) -> String {
        let kind = label(model.kind.isLocal ? "local" : "cloud")
        return Self.modelLabel(model, kind: kind, among: session.models)
    }

    static func modelLabel(_ model: ModelProfile, kind: String, among models: [ModelProfile]) -> String {
        let title = model.localPickerName
        let name = "\(title) (\(kind))"
        let peers = models.filter { $0.kind.isLocal == model.kind.isLocal && $0.localPickerName == title }
        return HandoffDestinationLabel.display(name, id: model.id.uuidString,
            choices: peers.map { ($0.id.uuidString, name) })
    }

    @ViewBuilder private var modelPicker: some View {
        let models = session.models
        if models.isEmpty {
            Text(label("unavailable")).foregroundStyle(DesktopWarning())
        } else {
            let options = models.map { model in
                DesktopOption(Optional(model.id), modelLabel(model))
            }
            DesktopPicker(label("model"), selection: $session.draft.model,
                          options: [.init(nil, label("pick"))] + options)
                .accessibilityIdentifier("translation-model")
                .onChange(of:models.map(\.id),initial:true) {
                    if !models.contains(where:{ $0.id == draft.model }) { session.draft.model = nil }
                }
        }
    }

    @ViewBuilder private var send: some View {
        let ready = session.input != nil
        if let retry = session.result?.retry {
            Text(verbatim:label("segments") + " " + retry.map(\.id).joined(separator:", "))
                .desktopUIFont(.callout).textSelection(.enabled)
            glossary.disabled(locked)
            Stepper("\(label("limit")) \(draft.limit)",value:$session.draft.limit,in:128...4096,step:128)
                .disabled(locked)
        }
        if session.engine == .apple {
            Text(label("appleScope")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if session.languages == nil || (session.availability == .installed && !ready) {
                Text(label("appleValidation")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        } else if !session.hasEnginePicker || session.engine != nil {
            Text(label("scope")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        if !ready && !draft.selected.isEmpty && draft.model != nil && !draft.target.isEmpty {
            Text(label("validation")).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
        Button(label(session.result == nil ? "translate" : "retry")) { session.translate() }
            .buttonStyle(.desktopFlatProminent).disabled(!ready || locked || !session.permits(session.operation))
            .accessibilityIdentifier("translation-submit")
    }

    @ViewBuilder private func comparison(_ result: TranslationResult) -> some View {
        columns {
            Text(verbatim:"\(label("detected")) \(result.detected) → \(draft.target)")
                .desktopUIFont(.headline).frame(maxWidth:.infinity,alignment:.leading)
            Button(label("reset")) { discard = true }.buttonStyle(.desktopFlat).disabled(locked)
        }
        if session.engine == .apple {
            appleSource
        } else if let model = session.models.first(where:{ $0.id == draft.model }) {
            Text(verbatim: modelLabel(model))
        } else { Text(label("unavailable")).foregroundStyle(DesktopWarning()) }
        if !result.usage.isEmpty {
            DisclosureGroup(label("tokens")) {
                ForEach(result.usage.indices, id: \.self) { i in
                    let usage = result.usage[i]
                    let counts = usage.map { ccText("Input \($0.0), output \($0.1)", "输入 \($0.0)，输出 \($0.1)") }
                    Text(verbatim: "\(i+1). " + (counts ?? label("unknown")))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
            }
        }
        if draft.format == "pdf" && session.engine != .apple { Text(label("pdf")).desktopUIFont(.callout) }
        if !result.failed.isEmpty, let note = session.page.copy.message("guide.retry") { Text(verbatim:note).desktopUIFont(.callout) }
        ForEach(result.units) { unit in
            Divider()
            columns {
                VStack(alignment:.leading,spacing:6) {
                    Text(verbatim:unit.id).desktopCodeFont().foregroundStyle(DesktopSecondary())
                    SelectionText(unit.source,style:.content)
                        .fixedSize(horizontal:false,vertical:true)
                }.frame(maxWidth:.infinity,alignment:.leading)
                if result.failed.contains(unit.id) {
                    Label(label("failed"),systemImage:"exclamationmark.triangle")
                        .foregroundStyle(DesktopWarning()).frame(maxWidth:.infinity,alignment:.leading)
                } else {
                    translated(unit)
                }
            }
        }
        if result.complete {
            Divider()
            columns {
                field("name",$session.outputName)
                DesktopPicker(label("format"), selection: $session.outputFormat,
                              options: [.init("text", "TXT"), .init("docx", "DOCX")])
            }.disabled(locked)
            columns {
                Button(label("copy")) { copy(result.plain) }.buttonStyle(.desktopFlat)
                Button(label("export")) { session.export() }.buttonStyle(.desktopFlatProminent)
                    .disabled(locked || session.outFile == nil || !session.permits("save-copy") ||
                              !session.permits("list-files") || !session.permits("prepare-" + session.outputFormat))
            }
            if let name = session.saved {
                Label(label("saved"),systemImage:"checkmark.circle")
                Text(verbatim: name).textSelection(.enabled)
            }
        }
    }

    private func translated(_ unit: TranslationSegment) -> some View {
        let text = Binding<String>(get:{ session.result?.edits[unit.id] ?? "" },set:{
            session.result?.edits[unit.id] = $0
            session.saved = nil
        })
        return HStack(alignment:.top) {
            TextField("",text:text,axis:.vertical).lineLimit(1...12).desktopContentFont().desktopInput(.multiline)
                .accessibilityLabel(label("edit") + " " + unit.id).disabled(locked)
            Button { copy(text.wrappedValue) } label: {
                Label(label("copy") + " " + unit.id,systemImage:"doc.on.doc")
            }.labelStyle(.iconOnly).buttonStyle(.desktopFlat).help(label("copy"))
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func copy(_ text: String) {
        guard session.current else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text,forType:.string)
    }
}
