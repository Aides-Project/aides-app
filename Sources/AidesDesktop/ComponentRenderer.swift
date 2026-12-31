import AidesCore
import AppKit
import SwiftUI

private struct RecordOfferKey: EnvironmentKey {
    static let defaultValue: (@MainActor (ComponentJSON) -> Void)? = nil
}
private struct ComponentReferenceKey: EnvironmentKey {
    static let defaultValue: (@MainActor (UUID, Int) -> Void)? = nil
}

extension EnvironmentValues {
    var recordOffer: (@MainActor (ComponentJSON) -> Void)? {
        get { self[RecordOfferKey.self] }
        set { self[RecordOfferKey.self] = newValue }
    }
    var componentReference: (@MainActor (UUID, Int) -> Void)? {
        get { self[ComponentReferenceKey.self] }
        set { self[ComponentReferenceKey.self] = newValue }
    }
}

/// The declarative "sheet" is an inline editor. Its Back button retains the
/// fields, so its enclosing native sheet still needs to know about edits.
/// Keep only field names, never another copy of mail, contacts or credentials.
struct InlineComponentDraft {
    private var fields = Set<String>()
    var dirty: Bool { !fields.isEmpty }

    mutating func reset(_ nodes: [ComponentJSON]) {
        for node in nodes {
            fields.remove(node.fieldID)
            reset(node.items("children"))
        }
    }

    mutating func edit(_ node: ComponentJSON, value: ComponentJSON?, defaults: ComponentJSON?) {
        let key = node.fieldID
        guard !key.isEmpty, node.text("type") != "search", node.text("action").isEmpty else { return }
        if value == defaults?[key] || (defaults?[key] == nil && value == .string("")) {
            fields.remove(key)
        } else {
            fields.insert(key)
        }
    }
}

struct ComponentRenderer: View {
    @Environment(\.desktopTypography) private var typography
    @Environment(\.selectionContext) private var selectionContext
    @Environment(\.desktopPalette) private var palette
    @Environment(\.componentNavigation) private var navigationRoute
    let page: ComponentPage
    let data: [String: ComponentJSON]
    @Binding var state: ComponentJSON
    var result: ComponentJSON?
    var resultAction: String? = nil
    var detachedReceipt: ComponentJSON? = nil
    let perform: (String, ComponentJSON) -> Void
    let navigate: (String) -> Void
    var binding: ComponentJSON? = nil
    var connector: ComponentJSON? = nil
    var workspaceHostSymbol: String = DeviceSymbol.generic
    var appleDevice: (@MainActor (UUID) -> String?)? = nil
    var documents: [ComponentJSON] = []
    var preview = false
    var offers: [String:[ComponentJSON]] = [:]
    var refresh: (() -> Void)?
    var drive: ComponentDriveControls?
    var inbox: InboxAccount?
    var received: InboxAttachments?
    var saveReceipt: ComponentJSON?
    var resetReceived: (() -> Void)?
    var selectMessages: (() -> Void)?
    var highlightedRecord: (source:String, record:String)?
    var openDay: ((ComponentJSON) -> Void)?
    var clearReceipt: (() -> Void)?
    var scroll: ScrollViewProxy?
    var git: GitPage?
    var github: GitHubPulls?
    var completedAppleWrite: String?
    var templates: IWorkTemplateControls?
    var mailReplyMenu: MailReplyMenu?
    var driveActions: ComponentDriveActions?
    var serviceDocuments: ServiceDocumentAccess?
    var storage: ComponentStorageContext?
    var driveLabels: DriveSourceLabels?
    var webDAVOperations: Set<String> = []
    var cloudflareOperations: Set<String>?
    var vercelOperations: Set<String>?
    var stagedMailRow: ComponentJSON?
    var locationContext: PageLocationContext?
    var openMeteo: OpenMeteoAttribution?
    var comparison: ComponentComparison?
    var serviceLinks: ComponentServiceLinks?
    var metSelection: MetSelection?
    var userEdited: ((ComponentJSON) -> Void)?
    var stripe: StripeNativeControls?
    var cardAccess: CardDAVAccess?
    var currentSources: Set<String> = []
    var readSummary: ServiceReadSummary? = nil
    private var cards: CardDAVAccess? { cardAccess ?? (isCardDAV ? .closed : nil) }
    struct Replacement {
        let action: String?
        let row, fields: ComponentJSON
        let binding: ComponentJSON?
        let page: ComponentJSON

        func notice(on page: ComponentPage) -> String {
            let next = action == nil
                ? ccText("Start a new entry", "新建记录")
                : ccText("Open the selected entry", "打开选中的记录")
            return [page.title, next, L10n.text("Only the unsaved changes in this form will be discarded.")]
                .joined(separator: "\n")
        }

        func current(fields: ComponentJSON, binding: ComponentJSON?, page: ComponentJSON) -> Bool {
            self.fields == fields && self.binding == binding && self.page == page
        }
    }
    @ViewState private var replacement: Replacement?
    @Environment(\.recordOffer) private var offer

    @ViewState private var editing: ComponentJSON?
    @ViewState private var inlineDraft = InlineComponentDraft()
    @ViewState private var submittedRow: ComponentJSON?
    @Environment(\.componentReference) private var reference

    private var isCardDAV: Bool { CardDAVPage.applies(binding, connector: connector) }

    var body: some View {
        VStack(alignment:.leading, spacing:16) {
            if let git { GitStatusLine(git:git) }
            // A committed change can remove the selected row. Render the
            // declared receipt once outside that editor after the re-read.
            if let detachedReceipt, let resultAction, let node = page.resultNode(for:resultAction) {
                let labels = page.resultLabels(for:node,actionID:resultAction,connector:connector,webDAVOperations:webDAVOperations)
                PresentationResult(node:node,title:page.localize(node.text("title")),result:detachedReceipt,
                    columns:node.strings("fields").map { PageColumn($0,in:node,page:page,resultLabels:labels) },
                    query:"",reference:nil)
            }
            if let saveReceipt, let node = page.resultNode(for:"attachmentsave") {
                PresentationResult(node:node,title:page.localize(node.text("title")),result:saveReceipt,
                    columns:node.strings("fields").map { PageColumn($0,in:node,page:page) },
                    query:"",reference:nil)
            }
            if let cards, !cards.canBrowse && !cards.canCreate {
                Label(L10n.text("Permission denied."), systemImage: "lock")
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if let editing, cards?.canCreate != false {
                HStack {
                    Button {
                        if templates != nil || isCardDAV { clearReceipt?(); submittedRow = nil }
                        self.editing = nil
                    } label: {
                        Label(L10n.text("Back"),systemImage:"chevron.left")
                    }.buttonStyle(.desktopFlat).keyboardShortcut(.cancelAction)
                    Text(page.localize(editing.text("title"))).desktopUIFont(.headline)
                    Spacer()
                }
                controls(editing.items("children"),row:.null,inForm:true)
            } else {
                controls(openMeteo?.controls ?? page.controls,row:.null)
            }
            if page.rendersResult, result != nil || detachedReceipt != nil, let resultAction,
               page.resultNode(for:resultAction) == nil {
                Label(L10n.text("Completed"),systemImage:"checkmark.circle")
                    .foregroundStyle(DesktopSecondary())
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .buttonStyle(.desktopFlat)
        .preference(key: SettingsDraftKey.self, value: inlineDraft.dirty)
        .alert(L10n.text("Discard unsaved changes?"), isPresented: Binding(
            get: { replacement != nil }, set: { if !$0 { replacement = nil } }
        ), presenting:replacement) { pending in
            Button(L10n.text("Discard changes"), role:.destructive) {
                if pending.current(fields: state, binding: binding, page: page.content) {
                    submit(pending.action,row:pending.row,confirmed:true)
                }
            }
            Button(L10n.text("Keep editing"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { pending in
            Text(verbatim: pending.notice(on: page))
        }
        .background {
            if let metSelection, !metSelection.ended {
                Color.clear
                    .onDisappear { metSelection.end() }
                    .onChange(of: metSelection.active(binding: binding, page: page.content), initial: true) {
                        if !metSelection.active(binding: binding, page: page.content) { metSelection.end() }
                    }
                    .task(id: metSelection.deadline) {
                        do { try await Task.sleep(until: metSelection.deadline, clock: .continuous) } catch { return }
                        if !Task.isCancelled { metSelection.end() }
                    }
            }
        }
        .onChange(of: cards) {
            if cards?.canCreate == false { editing = nil; submittedRow = nil }
        }
        .onChange(of: binding) { replacement = nil; inlineDraft = InlineComponentDraft() }
        .onChange(of: page.content) { replacement = nil; inlineDraft = InlineComponentDraft() }
        .onChange(of:drive?.paging.generation) { submittedRow = nil }
        .onChange(of: resultAction) {
            if userEdited != nil && resultAction == nil { submittedRow = nil; replacement = nil }
        }
        .onChange(of: result) {
            if let editor = page.editor, let resultAction, editor.fill.contains(resultAction), result != nil {
                scroll?.scrollTo("component-editor-" + (binding?.fieldID ?? ""),anchor:.top)
            }
            guard page.content["presentationVersion"]?.intValue == 4,
                  let editing, submittedRow == .null, let resultAction,
                  let action = page.action(resultAction),
                  ComponentPage.completedInsert(action, result:result) else { return }
            self.editing = nil
            submittedRow = nil
            state = ComponentPage.reset(editing.items("children"),in:state,defaults:page.content["state"])
            inlineDraft.reset(editing.items("children"))
        }
        .environment(\.componentMessages, page.localized ? page.copy : nil)
        .environment(\.layoutDirection, page.copy.direction)
        // Component copy controls wording and direction. Native date and numeric
        // controls use the same host locale as their corresponding table values.
        .environment(\.locale, L10n.locale)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .accessibilityElement(children: .contain)
        .accessibilityLabel(page.content["accessibility"]?.stringValue.map(page.localize) ?? page.title)
    }

    private func submit(_ action: String?, row: ComponentJSON, confirmed: Bool = false) {
        if !confirmed, let editor = page.editor, action.map(editor.fill.contains) ?? true, editor.nonempty(state) {
            replacement = Replacement(action: action, row: row, fields: state, binding: binding, page: page.content)
        } else if let action {
            submittedRow = row
            perform(action,row)
        } else if let editor = page.editor {
            clearReceipt?()
            submittedRow = nil
            state = editor.newEntry(state)
        }
    }

    private var inputState: Binding<ComponentJSON> {
        guard let editor = page.editor else { return $state }
        return Binding(get:{ state },set:{ state = editor.edit($0,after:state,data:data) })
    }

    // A label on a layout propagates to every descendant in SwiftUI.
    // Name the group while keeping each action and data point distinct.
    static let groupedAccessibilityTypes: Set<String> = [
        "calendar", "plot", "map", "chart", "list", "table", "result", "row", "stack",
        "group", "form", "multiselect", "segmented", "dateRange", "file", "search"
    ]

    // Only rows and stacks are transparent layout wrappers. Forms, groups,
    // sheets and record editors each start a new set of submit controls.
    static func hasSubmitButton(_ action: String, in nodes: [ComponentJSON],
                                visible: (ComponentJSON) -> Bool) -> Bool {
        nodes.contains { node in
            switch node.text("type") {
            case "button": return node.text("action") == action && visible(node)
            case "row", "stack":
                return visible(node) && hasSubmitButton(action, in: node.items("children"), visible: visible)
            default: return false
            }
        }
    }

    private func visible(_ node: ComponentJSON, row: ComponentJSON) -> Bool {
        guard node["visibleWhen"] == nil || state.flag(node.text("visibleWhen")),
              cards?.shows(node, row: row, result: result) != false,
              github?.shows(node) != false,
              driveActions?.shows(node,page:page,row:row,data:data,fields:state) != false else { return false }
        if node.text("type") == "button", let files = storage?.nextcloud,
           let id = page.action(node.text("action"))?.text("operation"),
           ["download","versions","previewfile"].contains(id) {
            return files.permits(id,row:row,listing:data["browse"],fields:state)
        }
        if node.text("type") == "button", let storage, storage.profile == .webdav,
           page.action(node.text("action"))?.text("operation") == "previewfile" {
            return storage.canPreviewWebDAV(row,listing:data["browse"],fields:state)
        }
        return true
    }

    private func controls(_ nodes: [ComponentJSON], row: ComponentJSON, inForm: Bool = false,
                          scope: [ComponentJSON]? = nil) -> some View {
        ForEach(nodes.indices, id: \.self) { index in
            let node = nodes[index]
            if !preview, let navigationRoute,
               let group = ComponentNavigationRoute.group(nodes, at: index, visible: { visible($0, row: row) }) {
                if !group.isEmpty {
                    ComponentPageNavigation(nodes: group.filter { visible($0, row: row) }, page: page,
                                            route: navigationRoute, navigate: navigate)
                }
            } else if visible(node, row: row) {
                let view = control(node, row: row, inForm: inForm, scope: scope ?? nodes)
                if let label = node["accessibility"]?.stringValue {
                    if Self.groupedAccessibilityTypes.contains(node.text("type")) ||
                        (node.text("type") == "input" && node["action"] != nil) {
                        view
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel(page.localize(label))
                    } else {
                        view.accessibilityLabel(page.localize(label))
                    }
                } else {
                    view
                }
            }
        }
    }

    private func userInput(_ node: ComponentJSON) -> Binding<ComponentJSON> {
        guard userEdited != nil || editing != nil else { return inputState }
        return Binding(get: { state }, set: { next in
            let changed = state[node.fieldID] != next[node.fieldID]
            inputState.wrappedValue = next
            if changed { trackEdit(node, value: next[node.fieldID]) }
        })
    }

    private func trackEdit(_ node: ComponentJSON, value: ComponentJSON?) {
        userEdited?(node)
        if editing != nil { inlineDraft.edit(node, value: value, defaults: page.content["state"]) }
    }

    private func value(_ node: ComponentJSON) -> Binding<String> {
        let key = node.fieldID
        return Binding(get: { state[key]?.printable ?? "" }, set: {
            state = state.updating(key, .string($0))
            trackEdit(node, value: .string($0))
        })
    }

    private func control(_ node: ComponentJSON, row: ComponentJSON, inForm: Bool, scope: [ComponentJSON]) -> AnyView {
        let title = page.localize(node.text("title"))
        if ["plot","formula"].contains(node.text("type")) {
            guard row == .null || node["source"] != nil || row == submittedRow else { return AnyView(EmptyView()) }
            return AnyView(PlotProjection(title:title,node:node,data:data,result:result,
                                          resultAction:resultAction,preview:preview))
        }
        let fields = node.strings("fields")
        let response = data[node.text("source")]
        let rows = ComponentPage.rows(response)
        let labels = driveLabels?.labels(for:node,page:page) ??
            CloudflareBinding.labels(node,page:page,action:resultAction,operations:cloudflareOperations)
            ?? page.resultLabels(for:node,actionID:resultAction,connector:connector,webDAVOperations:webDAVOperations)
        let columns = fields.map {
            let column = PageColumn($0, in:node, page:page, drive:driveActions, resultLabels:labels)
            return git?.column(column,in:node) ?? column
        }
        let raw: String
        if let params = node["arguments"]?.objectValue, page.localized {
            let values = params.mapValues { reference -> ComponentJSON in
                let path = reference.stringValue ?? ""
                let source = path.hasPrefix("$row.") ? row : state
                return source[String(path.split(separator: ".").last ?? "")] ?? .null
            }
            let count = Double(values["count"]?.printable ?? "")
            raw = page.copy.resolve(node.text("text"), values: values.mapValues { $0 == .null ? "—" : $0.printable }, count: count ?? 0)
        } else {
            raw = node["text"]?.stringValue.map(page.localize) ?? title
        }
        let text = columns.first.map { $0.display(response?[$0.key] ?? rows.first?[$0.key] ?? row[$0.key]) } ?? raw
        let key = node.fieldID
        let action = node.text("action")
        let children = node.items("children")
        let kind = node.text("type")
        if let driveActions,
           let picker = driveActions.replacementPicker(for:node,page:page,data:data,state:$state) {
            return AnyView(picker)
        }
        if let templates, kind == "input", key == templates.source.field {
            return AnyView(IWorkTemplateField(title: title, controls: templates))
        }
        if kind == "input", key == "incoming", inbox != nil || page.action("attachments")?.text("operation") == "attachments" {
            guard let received, row == received.row, !received.choices.isEmpty else { return AnyView(EmptyView()) }
            return AnyView(InboxAttachmentPicker(title:title,choices:received.choices,state:$state))
        }
        if inbox != nil, kind == "toggle", key == "filters", let refresh {
            return AnyView(InboxTools(state:$state,response:data["inbox"],refresh:refresh,select:selectMessages))
        }
        if inbox != nil, kind == "group", node.text("visibleWhen") == "filters", let refresh {
            return AnyView(VStack(alignment:.leading,spacing:10) {
                controls(InboxAccount.filterControls(children,result:data["inbox"]),row:row)
                Button(L10n.text("Apply filters"),action:refresh).buttonStyle(.desktopFlat)
            }.frame(maxWidth:.infinity,alignment:.leading).padding(12)
            .background(palette.shade.color,in:RoundedRectangle(cornerRadius:10)))
        }
        if inbox != nil && kind == "binding" && key.isEmpty {
            // The account header already shows the host alias. The connector
            // nickname may refer to the service instead of the account.
            return AnyView(EmptyView())
        }
        if !preview, let context = locationContext, let field = PageLocationContext.field(node,page:page),
           let source = page.sources.first(where:{ $0.fieldID == node.text("source") }),
           let grant = context.grant(source) {
            return AnyView(PageLocationField(context:context,grant:grant,source:source,field:field,
                title:title,required:node.flag("required"),state:inputState) { item in
                    AnyView(VStack(alignment:.leading,spacing:10) { controls(children,row:item) })
                })
        }
        // Scope generic continuations to live read-only lists. Inbox and drive
        // views have their own grant-aware paging and selection semantics.
        if !preview, row == .null, inbox == nil, drive == nil, driveActions == nil,
           let continuation = PresentationContinuation(node: node, page: page, data: data, fields: state,
                                                       binding: binding, refresh: refresh, currentSources: currentSources) {
            return AnyView(PresentationField(node: node, label: title, copy: page.copy,
                                             choices: options(node), documents: allowedDocuments,
                                             state: userInput(node), continuation: continuation))
        }
        if kind == "search" && action.isEmpty, let refresh {
            return AnyView(PageSearch(title:title,label:L10n.text("Search"),text:value(node),search:refresh,
                                      inbox:inbox != nil && key == "keyword",
                                      directory:drive?.listing.allowsBlank(key) == true))
        }
        if page.content["presentationVersion"]?.intValue == 4 && NativePresentation.inputs.contains(kind) &&
            kind != "toggle" && !(["input","search"].contains(kind) && !action.isEmpty) {
            return AnyView(PresentationField(node:node,label:title,copy:page.copy,
                choices:options(node),
                documents:allowedDocuments,state:userInput(node)))
        }
        switch kind {
        case "map":
            // Offline preview must not fetch tiles, disclose fixture coordinates
            // or resolve a real service. Live maps require ComponentMapPanel.
            guard preview else { return AnyView(Text(L10n.text("Review required"))) }
            return AnyView(VStack(alignment:.leading,spacing:8) {
                Label(title,systemImage:"map").desktopUIFont(.headline)
                Text(L10n.text("Apple Maps requires a connected workspace."))
                let actions = page.content.items("actions")
                if !actions.isEmpty {
                    DisclosureGroup(ccText("Declared actions", "已声明的操作")) {
                        Text(verbatim: actions.map(\.fieldID).joined(separator: "\n"))
                            .desktopCodeFont().textSelection(.enabled)
                    }
                }
            })
        case "badge","tag":
            return AnyView(Text(text).desktopUIFont(.callout,weight:.medium)
                .padding(.horizontal,8).padding(.vertical,4).background(palette.bubble.background,in:Capsule()))
        case "progress":
            let fraction = fields.first.flatMap { Double((response?[$0] ?? rows.first?[$0])?.printable ?? "") }
            return AnyView(ProgressView(title,value:fraction.map { min(1,max(0,$0)) }))
        case "row":
            return AnyView(ViewThatFits(in:.horizontal) {
                HStack(alignment:.top,spacing:16) { controls(children,row:row,inForm:inForm,scope:scope) }.fixedSize(horizontal:true,vertical:false)
                VStack(alignment:.leading,spacing:10) { controls(children,row:row,inForm:inForm,scope:scope) }
            })
        case "stack": return AnyView(VStack(alignment:.leading,spacing:12) { controls(children,row:row,inForm:inForm,scope:scope) })
        case "group", "form":
            return AnyView(VStack(alignment:.leading,spacing:10) {
                if kind == "form", page.editor?.form == key {
                    HStack {
                        if !title.isEmpty { Text(title).desktopUIFont(.headline) }
                        Spacer()
                        Button { submit(nil,row:.null) } label: {
                            Label(L10n.text("New"),systemImage:"square.and.pencil")
                        }.buttonStyle(.desktopFlat).accessibilityIdentifier("component-new-entry")
                    }.id("component-editor-" + (binding?.fieldID ?? ""))
                } else if !title.isEmpty { Text(title).desktopUIFont(.headline) }
                controls(children,row:row,inForm:inForm || kind == "form")
                if kind == "form", page.editor?.form == key, let mailReplyMenu {
                    mailReplyMenu
                }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(12)
             .background(palette.shade.color,in:RoundedRectangle(cornerRadius:10)))
        case "sheet":
            return AnyView(HStack {
                Spacer()
                Button {
                    if templates != nil || isCardDAV { clearReceipt?(); submittedRow = nil }
                    editing = node
                } label: {
                    Label(title,systemImage:"square.and.pencil")
                }.buttonStyle(.desktopFlat)
            })
        case "binding":
            if key.isEmpty, let summary = AppleBindingSummary.label(connector, page: binding, deviceName: appleDevice) {
                return AnyView(VStack(alignment: .leading, spacing: 4) {
                    if !title.isEmpty { Text(title).desktopUIFont(.callout).foregroundStyle(DesktopSecondary()) }
                    Text(verbatim: summary).desktopUIFont(.body, weight: .medium)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }.accessibilityElement(children: .combine))
            }
            let context = key.isEmpty ? page.assets["$directoryName"]?.stringValue ?? connector?["name"]?.stringValue :
                binding?["configuration"]?[key]?.stringValue
            return AnyView(VStack(alignment:.leading,spacing:4) {
                if !title.isEmpty { Text(title).desktopUIFont(.callout).foregroundStyle(DesktopSecondary()) }
                Text(verbatim: context ?? (preview ? L10n.text("Configured on the host") : L10n.text("Check the binding")))
                    .desktopUIFont(.body, weight: .medium).textSelection(.enabled)
                if key.isEmpty, let host = page.assets["$workspaceHost"]?.stringValue, !host.isEmpty {
                    Label(host, systemImage: workspaceHostSymbol).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        .textSelection(.enabled)
                }
            }.fixedSize(horizontal:false,vertical:true))
        case "text":
            if !preview, row == .null, inbox == nil, drive == nil, driveActions == nil, refresh != nil,
               binding?.text("kind") == "view", PresentationContinuation.showsCursor(node, page: page) {
                return AnyView(DisclosureGroup(ccText("Next page cursor", "下一页游标")) {
                    Text(verbatim: text).desktopCodeFont().textSelection(.enabled)
                })
            }
            // Preserve full instructions in scrolling forms, even when nested
            // groups propose a smaller height. Dashboard cards can compress.
            let widget = binding?.text("kind") == "widget"
            let wrap = inForm || storage?.nextcloud != nil
            if selectionContext == nil || widget || preview {
                return AnyView(Text(text).textSelection(.enabled).fixedSize(horizontal:false,vertical:wrap && !widget))
            }
            return AnyView(SelectionText(text).fixedSize(horizontal:false,vertical:wrap))
        case "icon": return AnyView(Image(systemName:text).accessibilityLabel(page.localize(node.text("accessibility"))))
        case "stat":
            return AnyView(VStack(alignment:.leading,spacing:5) {
                Text(title).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                Text(text).desktopUIFont(.largeTitle,weight:.semibold).monospacedDigit()
                    .lineLimit(2).minimumScaleFactor(0.65).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled).help(text)
            }.padding(.trailing,12))
        case "input","search":
            if let entry = page.action(action) {
                let explicit = Self.hasSubmitButton(action, in: scope) { visible($0, row: row) }
                let label = explicit ? nil : page.localize(entry.fieldName)
                let send: () -> Void = {
                    guard !buttonLocked(action, row: row) else { return }
                    if explicit {
                        // Return follows the declared button's review and row checks.
                        guard buttonEnabled(action, row: row) else { return }
                        submit(action, row: row)
                    } else if valid(action) {
                        if drive != nil { submit(action,row:row) }
                        else { perform(action,row) }
                    }
                }
                if kind == "input" {
                    // An action adds Return handling, not search chrome or initial focus.
                    let text = value(node)
                    func blank() -> Bool {
                        text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    return AnyView(VStack(alignment: .leading, spacing: 6) {
                        TextField("", text: text)
                            .desktopInput(label: title + (node.flag("required") ? " *" : ""))
                            .accessibilityIdentifier("component-field-" + key)
                            .onSubmit { if !blank() { send() } }
                        if let label {
                            Button(label, action: send).buttonStyle(.desktopFlat).disabled(blank())
                                .accessibilityIdentifier("component-action-" + action)
                        }
                    })
                }
                return AnyView(PageSearch(title: title, label: label, text: value(node), search: send))
            }
            if editing != nil {
                return AnyView(PageMultilineField(title: title, text: value(node)))
            }
            return AnyView(TextField(title,text:value(node),axis:.vertical)
                .lineLimit(2...8).desktopInput(.multiline).accessibilityLabel(title))
        case "toggle":
            return AnyView(Toggle(title,isOn:Binding(get:{state.flag(key)},set:{state = state.updating(key,.bool($0)); trackEdit(node, value: .bool($0))})).toggleStyle(.switch))
        case "picker":
            let labels = node.strings("optionLabels")
            let options = node.strings("options").enumerated().map { index, value in
                DesktopOption(value, page.localize(labels.indices.contains(index) ? labels[index] : value))
            }
            return AnyView(DesktopPicker(title, selection: value(node),
                                         options: [.init("", page.copy.emptySelectionLabel)] + options,
                                         placeholder: page.copy.emptySelectionLabel))
        case "button":
            if buttonLocked(action, row: row) {
                let reason = ccText("Check this feature and its source in Area settings.", "请在领域设置中检查此功能和来源。")
                return AnyView(Label(title,systemImage:"lock").foregroundStyle(DesktopSecondary())
                    .accessibilityHint(reason).help(reason))
            }
            return AnyView(Button(title) { submit(action,row:row) }
                .buttonStyle(.desktopFlat)
                .disabled(!buttonEnabled(action, row: row))
                .accessibilityIdentifier("component-action-"+action))
        case "navigation":
            if !preview, let navigationRoute {
                return AnyView(ComponentPageNavigation(nodes: [node], page: page, route: navigationRoute, navigate: navigate))
            }
            guard preview else { return AnyView(Text(verbatim: title).foregroundStyle(DesktopSecondary())) }
            return AnyView(Button { navigate(node.text("target")) } label: {
                Label(title,systemImage:"arrow.right")
            }.desktopLink())
        case "list","table":
            let entry = page.action(action)
            return AnyView(PresentationRows(table:kind == "table",title:title,columns:columns,rows:rows,
                action:entry.map { page.localize($0.fieldName) },perform:{submit(action,row:$0)},
                reference:useReference(node), highlightedRecord:highlightedRecord?.source == node.text("source") ? highlightedRecord?.record : nil,
                openRow:openDay, scroll:scroll, reset:{ item in
                    if node.text("source") == "inbox" { resetReceived?() }
                    if drive != nil || storage?.nextcloud != nil ||
                        (isCardDAV && CardDAVPage.clearOnSelection(item, detached: detachedReceipt)) {
                        clearReceipt?()
                    }
                    if page.editor == nil || submittedRow != .null { submittedRow = nil }
                    state = ComponentPage.reset(children, in:state, defaults:page.content["state"],row:item)
                }, editor:{ item in
                    AnyView(VStack(alignment:.leading,spacing:10) { controls(children,row:item) })
                },drivePager:drive?.pager(node.text("source"),fields:state,data:data))
                    .id(drive?.paging.generation))
        case "calendar":
            let create = node.text("createAction")
            return AnyView(PresentationCalendar(rows:rows, writable:page.action(action) != nil,
                canCreate:page.action(create) != nil, saved:result != nil && (resultAction == create || resultAction == action),
                create:{perform(create,$0)}, move:{perform(action,$0)}, preview:preview))
        case "chart":
            return AnyView(PresentationBars(title:title,rows:rows,columns:columns))
        case "result":
            if !preview, row == .null, node.text("itemsKey") == "items", let metSelection,
               metSelection.active(binding: binding, page: page.content) {
                let choices = metSelection.choices
                let chinese = page.copy.languages.first == "zh-Hans"
                let department = action == "departments" && fields == ["displayName", "departmentId"]
                if department && !choices.departments.isEmpty ||
                    action == choices.searchAction && fields == ["objectID"] && !choices.hits.isEmpty {
                    return AnyView(MetOptions(selection: metSelection, title: title, department: department,
                                              chinese: chinese, state: $state))
                }
                if action == "object", fields.contains("objectID"), fields.contains("citation") {
                    let detail = resultAction == action ? result : nil
                    let candidate = choices.candidate.flatMap { work in
                        work.id == state.text("objectID") && detail?.text("fetched") == work.fetched &&
                        detail?.items("items").first?.text("objectID") == work.id ? work : nil
                    }
                    if candidate != nil || !choices.works.isEmpty {
                        return AnyView(VStack(alignment: .leading, spacing: 12) {
                            MetComparisonPanel(selection: metSelection, candidate: candidate, chinese: chinese)
                            if let detail {
                                PresentationResult(node: node, title: title, result: detail, columns: columns,
                                    query: "", reference: nil, serviceLinks: serviceLinks)
                            }
                        })
                    }
                }
            }
            guard let result, resultAction == action, row == .null || row == submittedRow else { return AnyView(EmptyView()) }
            if let stripe {
                guard let read = stripe.result, read.operation == action, read.output == result,
                      read.fields == state, stripe.allowed.contains(action), node == page.resultNode(for:action)
                else { return AnyView(EmptyView()) }
                return AnyView(VStack(alignment:.leading,spacing:10) {
                    if !title.isEmpty { Text(title).desktopUIFont(.headline) }
                    StripeNativeSummary(result:read,allowed:stripe.allowed,chinese:page.copy.languages.first == "zh-Hans",
                                        select:stripe.select)
                    if !read.rows.isEmpty {
                        PresentationResult(node:node,title:"",result:result,columns:columns,query:"",
                                           reference:nil,serviceLinks:serviceLinks)
                    }
                }.privacySensitive())
            }
            if let comparison, action == "compare" {
                let source = comparison.report.source
                if node.text("itemsKey") == source.key {
                    let heading = title.isEmpty ? page.action(action).map { page.localize($0.fieldName) } ?? page.title : title
                    return AnyView(ComparisonPanel(context: comparison, serviceLinks: serviceLinks, columns: columns, title: heading,
                                                   chinese: page.copy.languages.first == "zh-Hans")
                        .id(comparison.approval))
                }
                if node["itemsKey"] == nil, Set(fields).isSubset(of: source.metadata),
                   page.controls.contains(where: {
                       $0.text("type") == "result" && $0.text("action") == action &&
                       $0.text("itemsKey") == source.key && $0["visibleWhen"] == nil
                   }) { return AnyView(EmptyView()) }
            }
            if github?.independent == true, action == "inspect" {
                return AnyView(GitHubInspectionResult(result:result,copy:page.copy))
            }
            if let templates, action == "templates" {
                return AnyView(IWorkTemplateRows(title: title, controls: templates))
            }
            // The paired items block carries the outcome. Keep any independent
            // facts in the summary (e.g. attribution and the actual check time).
            var displayed = columns
            if let readSummary, node.text("itemsKey") == "summary" {
                displayed.removeAll { $0.key == readSummary.field || $0.key == "retryAfter" }
                if displayed.isEmpty { return AnyView(EmptyView()) }
            }
            return AnyView(PresentationResult(node:node,title:title,result:result,columns:displayed,
                query:state.text(node.text("highlight")),reference:useReference(node),serviceLinks:serviceLinks,
                readSummary:node.text("itemsKey") == "items" ? readSummary : nil))
        case "image":
            if let value = page.assets[node.text("asset")]?.stringValue, value.utf8.count <= 700_000,
               let bytes = Data(base64Encoded: value), bytes.starts(with: [137,80,78,71,13,10,26,10]),
               let source = CGImageSourceCreateWithData(bytes as CFData, nil),
               let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1024
               ] as CFDictionary) {
                return AnyView(Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .frame(maxHeight: 220).accessibilityLabel(page.localize(node.text("accessibility"))))
            }
            return AnyView(Text(L10n.text("Image unavailable")).foregroundStyle(DesktopSecondary()))
        case "markdown":
            var rich = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
            rich.link = nil
            for run in rich.runs where run.inlinePresentationIntent?.contains(.code) == true {
                rich[run.range].font = Font.system(size: typography.codeSize, design: .monospaced)
            }
            return AnyView(SelectionText(rich:rich,style:.content))
        case "code", "diff":
            let lines = String(text.prefix(100_000)).components(separatedBy: "\n")
            return AnyView(ScrollView(.horizontal) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(lines.indices, id: \.self) { i in
                        SelectionText(lines[i],style:.code,foreground:node.text("type") != "diff" ? palette.text.color :
                            lines[i].hasPrefix("-") ? palette.deletion : lines[i].hasPrefix("+") ? palette.addition : palette.text.color)
                    }
                }.desktopCodeFont().textSelection(.enabled)
            })
        default: return AnyView(Text(L10n.text("Unsupported component page.")))
        }
    }

    private var allowedDocuments: [ComponentJSON] {
        guard let connector, connector.flag("enabled"), connector["id"] == binding?["connector"],
              connector["version"] == binding?["connectorVersion"] else { return [] }
        return documents.filter { $0.text("binding") == connector.fieldID && $0["version"]?.intValue != nil }
    }

    private func options(_ node: ComponentJSON) -> [(String,String)] {
        let options = git?.choices(node,page:page) ?? PageField.options(node,page:page,data:data,documents:allowedDocuments)
        if let cards, node.fieldID == "mode" { return options.filter { cards.fields.contains($0.0) } }
        return options
    }

    private func buttonLocked(_ action: String, row: ComponentJSON) -> Bool {
        guard let entry = page.action(action) else { return false }
        if let stripe { return row != .null || !stripe.allowed.contains(action) }
        if let files = storage?.nextcloud { return !files.accepts(entry,readOnly:false) }
        return serviceDocuments?.allowed.contains(entry.text("operation")) == false ||
            serviceDocuments?.allowsImmichRow(entry.text("operation"),row:row) == false ||
            (serviceDocuments?.service == "paperless" && ["compare","update"].contains(entry.text("operation")) && !row.flag("editable")) ||
            cloudflareOperations?.contains(entry.text("operation")) == false ||
            vercelOperations?.contains(entry.text("operation")) == false ||
            templates?.permits(action) == false ||
            inbox?.operations.contains(entry.text("operation")) == false || git?.allows(entry) == false
    }

    private func buttonEnabled(_ action: String, row: ComponentJSON) -> Bool {
        let incoming = inbox != nil ? InboxAttachmentAction(rawValue:action) : nil
        if action == "save", storage?.nextcloud != nil, let file = result?["file"],
           !NextcloudStagedFile.canSave(state.text("name"),original:file.text("name")) { return false }
        if action == "preview", storage?.nextcloud != nil, let file = result?["file"] {
            guard let limit = FilePreviewSupport.maximumBytes(for:file.text("name")),
                  let size = file["size"]?.intValue, (0...limit).contains(size) else { return false }
        }
        let ready = page.action(action).map { entry in
            guard incoming == .save || ComponentActionForm.ready(entry,result:result,data:data) else { return false }
            guard let incoming else { return true }
            guard incoming.matches(entry) else { return false }
            if incoming == .list { return true }
            guard received?.selected(state,row:row) != nil else { return false }
            if incoming == .preview { return (state["attachmentPage"]?.intValue ?? 0) >= 1 }
            guard let inbox else { return false }
            let sources = InboxSources(page:page,account:inbox)
            guard sources.directory != nil else { return false }
            if let listing = data["filelist"] { return listing.text("directory").utf8.count == 64 }
            return !sources.visible(on:page,fields:state).contains("filelist")
        } ?? false
        let review = page.action(action).map { !ComponentActionForm.ready($0,result:nil) } ?? false
        let previousRow = submittedRow ?? (action == "send" ? stagedMailRow : nil)
        let repeatable = (serviceDocuments?.service == "paperless" && page.action(action)?.text("operation") == "task") ||
            incoming != nil || (github?.canInspect == true && action == "inspect")
        // The selected Nextcloud row stages a file for controls outside the list.
        let staged = storage?.nextcloud != nil && row == .null && ["save","preview"].contains(action) &&
            (resultAction == "download" || resultAction == "preview") && result?["file"] != nil
        return ready && valid(action) && (!review || previousRow == row || staged) &&
            !(row == .null && action == completedAppleWrite) &&
            !(!repeatable && row != .null && result != nil && resultAction == action && submittedRow == row)
    }

    private func valid(_ action: String) -> Bool {
        guard page.content["presentationVersion"]?.intValue == 4, let entry = page.action(action) else { return true }
        if let editor = page.editor,
           !editor.canUse(entry,row:submittedRow ?? .null,previous:resultAction.flatMap(page.action),
                          result:result,state:state,data:data) { return false }
        var required = Set<String>()
        func collect(_ value: ComponentJSON) {
            if let key = value.stringValue, key.hasPrefix("$state.") { required.insert(String(key.dropFirst(7))) }
            value.objectValue?.values.forEach(collect)
            value.arrayValue?.forEach(collect)
        }
        collect(entry["input"] ?? .null)
        func ready(_ node: ComponentJSON) -> Bool {
            if NativePresentation.inputs.contains(node.text("type")), required.contains(node.fieldID) {
                let options = self.options(node)
                let current = state[node.fieldID]
                if node.text("type") == "file", current != .object([:]), !allowedDocuments.contains(where: {
                    $0["id"] == current?["id"] && $0["version"] == current?["version"]
                }) { return false }
                if !PageField.valid(node,value:current,choices:options.map(\.0)) { return false }
            }
            return node.items("children").allSatisfy(ready)
        }
        return page.controls.allSatisfy(ready)
    }

    private func useReference(_ node: ComponentJSON) -> ((ComponentJSON) -> (() -> Void)?)? {
        // Human mail views never offer cached data or documents to Chat.
        guard inbox == nil else { return nil }
        if let keys = node["reference"], let offer, let proposals = offers[node.text("source")] {
            let rows = ComponentPage.rows(data[node.text("source")])
            return { row in
                guard let index = rows.firstIndex(of:row), let evidence = proposals.first(where: {
                    $0["fields"] == keys && $0["index"]?.intValue == index
                }) else { return nil }
                return { offer(evidence) }
            }
        }
        guard node.flag("documents"), let reference, let connector, connector.flag("enabled"),
              connector["id"] == binding?["connector"], connector["installation"] == binding?["installation"],
              connector["version"] == binding?["connectorVersion"], connector["area"] == binding?["area"] else { return nil }
        return { item in
            guard let copy = ComponentPage.documentIdentity(item, in:documents, binding:connector.fieldID) else { return nil }
            return { reference(copy.id,copy.version) }
        }
    }
}

/// Busy page refresh disables the field on first appearance. Consume focus
/// only after SwiftUI has attached and enabled the initial control.
struct InitialPageFocus {
    private var requested = false
    mutating func request(enabled: Bool, cancelled: Bool) -> Bool {
        guard enabled, !cancelled, !requested else { return false }
        requested = true
        return true
    }
}

private struct PageSearch: View {
    let title: String
    let label: String?
    @Binding var text: String
    let search: () -> Void
    var inbox = false
    var directory = false
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled
    @ViewState private var initial = InitialPageFocus()

    private var blank: Bool { !inbox && !directory && text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
    var body: some View {
        HStack {
            HStack(spacing: 6) {
                Image(systemName:"magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                TextField(title,text:$text).textFieldStyle(.plain).focused($focused)
                    .accessibilityIdentifier("component-search-field")
                    .onSubmit { if !blank { search() } }.accessibilityLabel(title)
                DesktopClearSearch(text: $text) { focused = true }
            }.desktopInput(.search)
            if let label { Button(label,action:search).buttonStyle(.desktopFlat).disabled(blank) }
        }
        .task(id: enabled) {
            guard enabled && !inbox else { return }
            await Task.yield()
            if initial.request(enabled:enabled,cancelled:Task.isCancelled) { focused = true }
        }
    }
}

/// Native form sheets accept pasted records and multiline drafts without
/// running them through the single-line field editor's newline conversion.
private struct PageMultilineField: View {
    let title: String
    @Binding var text: String
    @Environment(\.desktopTypography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).desktopUIFont(.callout)
            TextEditor(text: $text)
                .desktopCodeFont()
                .scrollContentBackground(.hidden)
                .frame(height: max(112, typography.codeSize * 6))
                .desktopInput(.multiline)
                .accessibilityLabel(title)
        }
    }
}
