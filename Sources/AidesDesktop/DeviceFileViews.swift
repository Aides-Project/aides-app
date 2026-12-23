import AidesCore
import SwiftUI

extension Workspace {
    func deviceLabel(_ id:UUID?) -> String {
        guard let id else { return L10n.text("Unknown") }
        let alias = files.board.profiles.first(where:{ $0.id == id })?.alias ?? ""
        let name = alias.isEmpty ? state.devices.first(where:{ $0.id == id })?.name ?? L10n.text("Unknown") : alias
        var parts = [name]
        if deviceID == id { parts.append(L10n.text("This Mac")) }
        if files.board.host == id { parts.append(L10n.text("Workspace host")) }
        if state.devices.filter({ $0.name == name }).count > 1 || files.board.profiles.filter({ $0.alias == name }).count > 1 {
            parts.append(String(id.uuidString.prefix(6)))
        }
        return parts.joined(separator:" · ")
    }
}

struct DeviceControls: View {
    let workspace: Workspace
    @ViewState private var editing = false
    @ViewState private var alias = ""
    private var files: DeviceSession { workspace.files }
    var body: some View {
        Toggle(L10n.text("Allow system monitoring on this Mac"), isOn: Binding(
            get: { files.systemGrant != nil }, set: { value in Task { await files.allowSystemSampling(value) } }
        )).toggleStyle(.switch).disabled(files.updatingSystemGrant)
        Text(L10n.text("Allow selected components to read CPU, memory and startup data volume usage. Turning this off invalidates previous selections."))
            .desktopUIFont(.caption).foregroundStyle(.secondary)
        Toggle(L10n.text("Allow file actions on this Mac"),isOn:Binding(get:{ files.enabled },set:{ enabled in
            Task { await files.configure(alias:files.alias,enabled:enabled) }
        })).toggleStyle(.switch)
        if editing {
            TextField(L10n.text("Device alias"),text:$alias).desktopInput()
                .preference(key:SettingsDraftKey.self,value:alias.trimmed != files.alias)
            SettingsActions {
                Button(L10n.text("Cancel")) { editing = false }
                Button(L10n.text("Save")) {
                    Task {
                        await files.configure(alias:alias,enabled:files.enabled)
                        if files.warning == nil { editing = false }
                    }
                }
                .disabled(!alias.trimmed.isEmpty && (!FileAction.leaf(alias.trimmed) || alias.trimmed.utf8.count > 80))
            }
        } else {
            Button(L10n.text("Device alias")) { alias = files.alias; editing = true }
        }
        if let folder = files.folder {
            Text(verbatim:folder.url.path).textSelection(.enabled)
            Button(L10n.text("Stop sharing folder")) { Task { await files.configure(alias:files.alias,enabled:files.enabled,clear:true) } }
        }
        if let warning = files.warning { Text(L10n.lookup(warning)).foregroundStyle(.secondary) }
    }
}

struct TargetPicker: View {
    let workspace: Workspace
    let chat: Chat
    let close: () -> Void
    var body: some View {
        Menu {
            Button(L10n.text("Automatic")) { workspace.files.targets[chat.id] = nil; close() }
            ForEach(workspace.state.devices) { device in
                Button(workspace.deviceLabel(device.id)) { workspace.files.targets[chat.id] = device.id; close() }
            }
        } label: { Label(L10n.text("Target device"),systemImage:"desktopcomputer") }
        .menuStyle(.borderlessButton).accessibilityLabel(L10n.text("Target device"))
    }
}

extension FileAction {
    var title: String {
        switch self {
        case .save: L10n.text("Save Markdown")
        case .list: L10n.text("List files")
        case .read: L10n.text("Read file")
        case .rename: L10n.text("Rename file")
        case .folder: L10n.text("Create folder")
        case .organize: L10n.text("Move files by extension")
        }
    }
}

struct FileReview: View {
    let workspace: Workspace
    let ticket: FileTicket
    @ViewState private var preview: String?
    private static func status(_ raw:String) -> String {
        let labels = ["pending":"Needs approval","approved":"Approved","denied":"Cancelled","dispatched":"In progress",
                      "unknown":"Check result","verified":"Completed","failed":"Failed","ready":"Ready",
                      "skipped":"Skipped","done":"Done","unattempted":"Not attempted"]
        return L10n.lookup(labels[raw] ?? "Unknown")
    }
    private var b: FileBasis { ticket.basis }
    private var files: DeviceSession { workspace.files }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(verbatim:b.action.title + " · " + Self.status(ticket.status.rawValue)).desktopUIFont(.headline)
            Text(verbatim:L10n.text("Initiator") + " · " + workspace.deviceLabel(b.origin))
            Text(verbatim:L10n.text("Target device") + " · " + workspace.deviceLabel(b.target))
            if let grant = files.board.profiles.first(where:{ $0.id == b.target })?.grant, grant.version == b.generation {
                Text(verbatim:grant.label + " · " + String(b.steps.count) + " · " + ticket.basis.expires.formatted())
            }
            if ticket.status == .dispatched {
                ProgressView(value:Double(ticket.outcomes.filter { $0 != .ready }.count),total:Double(b.steps.count))
                    .accessibilityLabel(L10n.text("In progress"))
            }
            if b.action == .save {
                Text(b.artifact == nil ? L10n.text("Verified project report") : L10n.text("Selected assistant response"))
                Text(verbatim:L10n.text("Workspace host") + " → " + workspace.deviceLabel(b.target) + " · \(b.bytes) B")
                Text(verbatim:b.digest ?? "").desktopUIFont(.caption,design:.monospaced).textSelection(.enabled)
            } else if b.action == .read {
                Text(L10n.text("Send up to 64 KiB to the host for a private preview. No model access."))
            }
            if let approver = ticket.approver, ticket.status != .denied { Text(verbatim:L10n.text("Approved by") + " · " + workspace.deviceLabel(approver)) }
            ForEach(Array(b.steps.enumerated()),id:\.element.id) { index,step in
                let prefix = step.source.map { $0.name + " → " } ?? ""
                let path = (step.folder.map { $0 + "/" } ?? "") + step.name
                Text(verbatim:prefix + path + " · " + Self.status(ticket.outcomes[index].rawValue))
                    .desktopUIFont(.callout).textSelection(.enabled)
            }
            HStack {
                if ticket.status == .pending {
                    Button(L10n.text("Approve this plan")) { Task { await files.decide(ticket,.decide) } }
                        .buttonStyle(.desktopFlatProminent)
                }
                if [.pending,.approved,.dispatched].contains(ticket.status) {
                    Button(L10n.text("Cancel")) { Task { await files.decide(ticket,.cancel) } }
                }
                if b.action == .read && ticket.status == .verified && b.caller == workspace.deviceID {
                    if preview == nil {
                        Button(L10n.text("View once")) { Task { preview = await files.readOnce(ticket) } }
                    }
                }
            }
            if let preview, files.board.profiles.first(where:{ $0.id == b.target })?.grant?.version == b.generation {
                Text(verbatim:preview).textSelection(.enabled)
            }
        }.onDisappear { preview = nil }.frame(maxWidth:.infinity,alignment:.leading).padding(12).background(.quaternary,in:RoundedRectangle(cornerRadius:12))
    }
}

struct DeviceFilePanel: View {
    let workspace: Workspace
    let chat: Chat
    @Environment(\.dismiss) private var dismiss
    @ViewState private var target: UUID?
    @ViewState private var action: FileAction?
    @ViewState private var source = ""
    @ViewState private var name = ""
    @ViewState private var artifact: UUID?
    private var files:DeviceSession { workspace.files }
    private var turn: DeviceTurn? { files.board.turns.first { $0.chat == chat.id } }
    private var resolved:UUID? { target ?? turn?.target }
    private var profile:DeviceProfile? { files.board.profiles.first { $0.id == resolved } }
    private var live:Chat { workspace.state.chats.first(where:{ $0.id == chat.id }) ?? chat }
    private var intent:FileAction { action ?? turn?.action ?? .list }
    private var tickets:[FileTicket] {
        let ids = Set(workspace.state.tasks.filter { $0.chatID == chat.id }.map(\.id))
        return files.board.tickets.filter { ids.contains($0.basis.run) || $0.basis.run == turn?.id }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(L10n.text("Device files")).desktopUIFont(.title2,weight:.semibold)
                Spacer()
                Button(L10n.text("Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    Button(L10n.text("Choose a folder on this Mac…")) { Task { await files.choose(chat) } }
                    Text(L10n.text("Share file names in this chat’s area and project. Reading or changing files requires a separate plan."))
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                    if let local = files.folder, local.grant.matches(chat) {
                        HStack {
                            Button(L10n.text("Refresh")) { Task { await files.choose(chat,offset:local.grant.offset) } }
                            if local.grant.offset > 0 {
                                Button(L10n.text("Previous")) { Task { await files.choose(chat,offset:local.grant.offset - 64) } }
                            }
                            if local.grant.more {
                                Button(L10n.text("Next")) { Task { await files.choose(chat,offset:local.grant.offset + 64) } }
                            }
                        }
                    }
                    if let turn { proposal(turn) }
                    else { Text(L10n.text("Send a message to start a file plan.")) }
                    if let warning = files.warning { Text(L10n.lookup(warning)).foregroundStyle(DesktopWarning()) }
                    ForEach(tickets.reversed()) { FileReview(workspace:workspace,ticket:$0) }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
        }.padding(20).frame(minWidth:390,idealWidth:520,maxWidth:620,minHeight:380,idealHeight:560)
    }

    @ViewBuilder private func proposal(_ turn:DeviceTurn) -> some View {
        if turn.clarify && target == nil { Text(L10n.text("Which device should handle these files?")).desktopUIFont(.headline) }
        Picker(L10n.text("Target device"),selection:Binding(get:{ resolved },set:{ target = $0; source = "" })) {
            Text(L10n.text("Choose device")).tag(UUID?.none)
            ForEach(workspace.state.devices) { entry in Text(verbatim:workspace.deviceLabel(entry.id)).tag(Optional(entry.id)) }
        }.desktopSelectionControl()
        if let profile, let grant = profile.grant, grant.matches(chat) {
            Text(verbatim:grant.label + " · " + (profile.available ? L10n.text("Online") : L10n.text("Offline")))
            Picker(L10n.text("Action"),selection:Binding(get:{ intent },set:{ action = $0; source = ""; name = "" })) {
                ForEach(FileAction.allCases,id:\.self) { op in Text(op.title).tag(op) }
            }.desktopSelectionControl()
            if intent == .list {
                ForEach(grant.listing) { item in Label(item.name,systemImage:item.directory ? "folder" : "doc") }
            } else {
                if intent == .read || intent == .rename {
                    Picker(L10n.text("File"),selection:$source) {
                        Text(L10n.text("Choose file")).tag("")
                        ForEach(grant.listing.filter { !$0.directory }) { item in Text(verbatim:item.name).tag(item.name) }
                    }.desktopSelectionControl()
                }
                if intent == .organize { TextField(L10n.text("Extension (pdf)"),text:$source).desktopInput() }
                if intent == .save {
                    Picker(L10n.text("Source"),selection:$artifact) {
                        Text(L10n.text("Verified project report")).tag(UUID?.none)
                        ForEach(live.messages.filter { $0.role == .assistant }) { message in
                            Text(verbatim:String(message.text.prefix(70))).tag(Optional(message.id))
                        }
                    }.desktopSelectionControl()
                }
                if intent != .read {
                    TextField(intent == .save ? "Report.md" : L10n.text("Destination name"),text:$name).desktopInput()
                }
                Button(L10n.text("Preview plan")) {
                    Task { await files.propose(turn,target:profile.id,action:intent,source:intent == .organize && source.isEmpty ? "pdf" : source,
                                               name:name,artifact:artifact) }
                }.disabled(!profile.available || (intent != .read && !FileAction.leaf(name)))
            }
        } else if resolved != nil {
            Text(L10n.text("Choose a folder on the selected device in this area and project."))
        }
    }
}
