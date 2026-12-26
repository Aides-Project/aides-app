import AidesCore
import SwiftUI

struct FileCopyButton: View {
    let workspace: Workspace
    let source: FileLocation
    let item: FileLocationItem
    @ViewState private var session: ChatSession?

    var body: some View {
        if source.status == .available, source.actions.contains(.read), FileCopyPlan.supports(item) {
            Button {
                session = ChatSession(workspace)
            } label: {
                Label(L10n.text("Save a copy to…"),systemImage:"doc.on.doc")
            }
            .accessibilityIdentifier("file-copy-choose")
            .sheet(item:$session) { live in
                FileCopySheet(workspace:workspace,session:live,reference:source.reference,original:item)
            }
        } else if source.status == .available, source.actions.contains(.read), item.kind == "file",
                  (item.size ?? 0) > FileCopyPlan.maximumBytes {
            Text(L10n.text("Copies support files up to 192 KiB.")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
    }
}

/// A second paired device can review the exact request without receiving the
/// origin's listing handles. An interrupted client can check a prior outcome.
struct FileCopyInboxButton: View {
    let workspace: Workspace
    let reference: FileLocationReference
    @ViewState private var session: ChatSession?

    var body: some View {
        Button { session = ChatSession(workspace) } label: {
            Label(L10n.text("File copy requests"),systemImage:"checklist")
        }.help(L10n.text("File copy requests"))
        .accessibilityIdentifier("file-copy-inbox")
        .sheet(item:$session) { live in
            FileCopySheet(workspace:workspace,session:live,reference:reference,original:nil)
        }
    }
}

extension FileCopyRequest {
    func matchesReceipt(_ reply: FileCopyReply) -> Bool {
        if reply.review != nil && (reply.status != .waiting || reply.id == nil) { return false }
        switch self {
        case .status(_, let id), .cancel(_, let id), .approve(_, let id, _):
            if let received = reply.id { return received == id }
            return !reply.status.running && ![.waiting, .verified].contains(reply.status)
        case .prepare:
            // Preparing a review cannot have written or verified anything.
            if reply.status == .waiting { return reply.id != nil && reply.review != nil }
            return !reply.status.running && reply.status != .verified
        case .pending:
            return reply.id == nil && reply.review == nil && reply.status != .verified && !reply.status.running
        }
    }

    /// Only destination inspection is synchronous. After approval the host
    /// runs the copy in the background and both devices poll for its receipt.
    func waitsForApple(at location: FileLocation?) -> Bool {
        guard case .prepare(let plan) = self, let location else { return false }
        return location.id == plan.target && location.provider == .apple
    }
}

private struct FileCopySheet: View {
    let workspace: Workspace
    let session: ChatSession
    let reference: FileLocationReference
    let original: FileLocationItem?

    @Environment(\.dismiss) private var dismiss
    @ViewState private var locations = [FileLocation]()
    @ViewState private var sourceLocation: FileLocation?
    @ViewState private var target: FileLocation?
    @ViewState private var path = [FileLocationItem]()
    @ViewState private var folders = [FileLocationItem]()
    @ViewState private var next: Int?
    @ViewState private var name = ""
    @ViewState private var initialized = false
    @ViewState private var reply: FileCopyReply?
    @ViewState private var busy = false
    @ViewState private var failure: String?
    @ViewState private var live = true
    @ViewState private var refresh = UUID()

    private struct Poll: Equatable { let id: UUID?; let status: FileCopyStatus? }

    private var connected: Bool {
        live && ChatSession(workspace) == session && workspace.currentWorkspaceID == reference.workspace
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            DesktopSectionHeader(L10n.text(original == nil ? "File copy requests" : "Save a copy to…"))
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    if let failure {
                        Text(failure).foregroundStyle(DesktopWarning())
                        if let id = reply?.id {
                            Button(L10n.text("Check copy status")) { send(.status(workspace:reference.workspace,id:id)) }
                        } else {
                            Button(L10n.text("Retry")) { refresh = UUID() }
                        }
                    } else if let reply, let id = reply.id {
                        Text(verbatim:String(id.uuidString.prefix(8))).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                        if let review = reply.review { FileCopySummary(workspace:workspace,review:review) }
                        else { Text(FileCopyMessage.text(reply.status)) }
                        if reply.status.running {
                            ProgressView().controlSize(.small)
                        } else if reply.status == .unknown {
                            Button(L10n.text("Check copy status")) { send(.status(workspace:reference.workspace,id:id)) }
                        }
                    } else if reply?.status == .conflict {
                        Text(FileCopyMessage.text(.conflict))
                    } else if let original {
                        picker(original)
                    } else if let reply {
                        inbox(reply)
                    }
                    if busy { ProgressView().controlSize(.small) }
                }
                .frame(maxWidth:.infinity,alignment:.leading)
                .fixedSize(horizontal:false,vertical:true)
                .disabled(busy)
            }
            Divider()
            actions
        }
        .desktopUIFont(.body)
        .padding(18).privacySensitive()
        .managementSheetSize(SourcePanel.size(height: 480))
        .interactiveDismissDisabled(busy || reply?.status.running == true || reply?.review != nil)
        .onChange(of:connected) { _, active in if !active { clear(); dismiss() } }
        .onDisappear { live = false; clear() }
        .task(id:refresh) { await load() }
        .task(id:Poll(id:reply?.id,status:reply?.status)) {
            guard let id = reply?.id else { return }
            while !Task.isCancelled && connected && (reply?.status.running == true || reply?.review != nil) {
                do {
                    try await Task.sleep(for:reply?.status.running == true ? .milliseconds(450) : .seconds(2))
                    guard !busy, failure == nil else { continue }
                    let latest = try await request(.status(workspace:reference.workspace,id:id))
                    guard !Task.isCancelled, reply?.id == id else { return }
                    guard !busy else { continue }
                    if reply?.status != .waiting && latest.status == .waiting { continue }
                    guard latest.id == id else {
                        clear()
                        failure = FileCopyMessage.text(latest.status)
                        return
                    }
                    reply = latest
                } catch {
                    if !Task.isCancelled { interrupted() }
                    return
                }
            }
        }
    }

    @ViewBuilder private func picker(_ file: FileLocationItem) -> some View {
        SettingsDetail(L10n.text("Source"), value: file.name)
        if let source = sourceLocation {
            Text(verbatim: workspace.copyLabel(source)).desktopUIFont(.callout)
        }
        Divider()
        DesktopSectionHeader(L10n.text("Destination"))
        if let target {
            Text(verbatim:workspace.copyLabel(target,saving:true)).desktopUIFont(.callout)
            TextField("",text:$name).desktopInput(label:L10n.text("Copy name"))
                .accessibilityIdentifier("file-copy-name")
            if draft?.valid == false {
                Text(L10n.text("Use a visible file name without paths or surrounding spaces."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
            }
            Button(L10n.text("Up one level")) {
                if path.isEmpty { self.target = nil; folders = []; next = nil }
                else { path.removeLast(); browse(target) }
            }.buttonStyle(.desktopFlat)
            if !path.isEmpty { Text(verbatim:path.map(\.name).joined(separator:" › ")) }
            ForEach(folders) { item in
                Button { path.append(item); browse(target) } label: {
                    Label(item.name,systemImage:"folder").frame(maxWidth:.infinity,alignment:.leading)
                }.buttonStyle(.desktopFlat)
            }
            if let next { Button(L10n.text("More")) { browse(target,offset:next) } }
        } else if locations.isEmpty && !busy {
            Text(L10n.text("No writable locations. Check your connections and folder permissions."))
        } else {
            ForEach(locations) { location in
                if FileCopyPlan.accepts(bytes:file.size ?? -1,at:location.provider) {
                    Button {
                        target = location
                        path = []
                        browse(location)
                    } label: {
                        Label(workspace.copyLabel(location,saving:true),systemImage:"folder")
                            .frame(maxWidth:.infinity,alignment:.leading)
                    }.buttonStyle(.desktopFlat)
                } else if location.provider == .onedrive, file.size == 0 {
                    VStack(alignment:.leading) {
                        Text(verbatim:workspace.copyLabel(location,saving:true))
                        Text(L10n.text("OneDrive uploads require a nonempty file.")).desktopUIFont(.caption)
                    }.foregroundStyle(DesktopSecondary())
                }
            }
        }
    }

    @ViewBuilder private func inbox(_ result: FileCopyReply) -> some View {
        DesktopSectionHeader(L10n.text("Waiting for review"))
        if result.pending.isEmpty { Text(L10n.text("No pending file copies.")) }
        ForEach(result.pending,id:\.self) { id in receiptButton(id) }
        if !result.recent.isEmpty {
            DesktopSectionHeader(L10n.text("Recent copy receipts"))
            ForEach(result.recent,id:\.self) { id in receiptButton(id) }
        }
    }

    private func receiptButton(_ id: UUID) -> some View {
        Button(String(id.uuidString.prefix(8))) {
            send(.status(workspace:reference.workspace,id:id))
        }.buttonStyle(.desktopFlat)
    }

    private var draft: FileCopyPlan? {
        guard let original, let target, FileCopyPlan.accepts(bytes:original.size ?? -1,at:target.provider) else { return nil }
        return .init(source:reference,item:original.id,target:target.reference,folder:path.last?.id,name:name)
    }

    private var actions: some View {
        SettingsActions(alignment: .trailing) {
            if let id = reply?.id, reply?.status.running == true || reply?.review != nil {
                Button(L10n.text("Cancel"),role:.cancel) {
                    send(.cancel(workspace:reference.workspace,id:id))
                }.keyboardShortcut(.cancelAction)
                if let review = reply?.review, failure == nil {
                    Button(L10n.text("Approve copy")) {
                        send(.approve(workspace:reference.workspace,id:id,approval:review.approval))
                    }.buttonStyle(.desktopFlatProminent).accessibilityIdentifier("file-copy-approve")
                }
            } else {
                Button(L10n.text("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
                if let draft, reply == nil, failure == nil {
                    Button(L10n.text("Review copy")) { send(.prepare(draft)) }
                        .buttonStyle(.desktopFlatProminent).disabled(!draft.valid)
                } else if reply?.status == .conflict, original != nil {
                    Button(L10n.text("Choose another name")) { refresh = UUID() }
                }
            }
        }.disabled(busy)
    }

    private func clear() {
        reply = nil
        locations = []
        sourceLocation = nil
        target = nil
        path = []
        folders = []
        next = nil
        failure = nil
    }

    private func load() async {
        clear()
        busy = true
        defer { busy = false }
        do {
            if let original {
                if !initialized { name = original.name; initialized = true }
                let result = try await list(FileLocationRequest(workspace:reference.workspace,area:reference.area,
                                                                project:reference.project))
                let sources = result.locations.filter { $0.id == reference && $0.status == .available && $0.actions.contains(.read) }
                guard sources.count == 1 else { throw ServerError.invalidResponse }
                sourceLocation = sources.first
                locations = result.locations.filter { $0.status == .available && $0.actions.contains(.create) &&
                    ($0.provider != .apple || $0.actions.contains(.details)) }
            } else {
                let inbox = try await request(.pending(workspace:reference.workspace,area:reference.area,project:reference.project))
                if inbox.status == .waiting { reply = inbox }
                else { failure = FileCopyMessage.text(inbox.status) }
            }
        } catch { if !Task.isCancelled { interrupted() } }
    }

    private func browse(_ selected: FileLocation, offset: Int = 0) {
        if offset == 0 { folders = []; next = nil }
        guard selected.provider != .host else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let response = try await list(.init(workspace:reference.workspace,area:reference.area,
                    project:reference.project,reference:selected.reference,action:.browse,item:path.last?.id,offset:offset))
                guard [.available,.empty,.partial].contains(response.status) else { throw ServerError.invalidResponse }
                folders += response.items.filter { $0.kind == "folder" && $0.actions.isSuperset(of:[.browse,.create]) }
                next = response.next
            } catch { interrupted() }
        }
    }

    private func interrupted() {
        if let id = reply?.id {
            reply = .init(.unknown,id:id)
            failure = L10n.text("Connection interrupted. Check the receipt before trying another copy.")
        } else {
            clear()
            failure = L10n.text("The selection expired or changed. Review the resource and choose again.")
        }
    }

    private func send(_ call: FileCopyRequest) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await request(call)
                failure = nil
                reply = result
                if result.id == nil, result.status != .conflict {
                    clear()
                    failure = FileCopyMessage.text(result.status)
                }
            } catch { interrupted() }
        }
    }

    private func request(_ body: FileCopyRequest) async throws -> FileCopyReply {
        guard connected else { throw CancellationError() }
        let result: FileCopyReply = try await workspace.authenticated().post(
            ["file-copy"], body:body, waitingForApple:body.waitsForApple(at:target))
        guard connected, !Task.isCancelled else { throw CancellationError() }
        guard body.matchesReceipt(result) else { throw ServerError.invalidResponse }
        return result
    }

    private func list(_ body: FileLocationRequest) async throws -> FileLocationReply {
        guard connected else { throw CancellationError() }
        let result: FileLocationReply = try await workspace.authenticated().post(
            ["file-locations"], body:body, waitingForApple:body.waitsForApple(at:target))
        guard connected, !Task.isCancelled else { throw CancellationError() }
        return result
    }
}

extension Workspace {
    func copyLabel(_ location: FileLocation, saving: Bool = false) -> String {
        let folder = saving ? location.outputRoot ?? location.root : location.root
        return [location.name,location.account,location.device.map { deviceLabel($0) },
                folder,String(location.reference.binding.uuidString.prefix(8))]
            .compactMap { $0 }.joined(separator:" · ")
    }
}

struct FileCopySummary: View {
    let workspace: Workspace
    let review: FileCopyReview

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(L10n.text("Requested by") + " · " + workspace.deviceLabel(review.origin))
            Text(L10n.text("Workspace host") + " · " + workspace.deviceLabel(review.host))
            DesktopSectionHeader(L10n.text("Read and transfer once"))
            Text(verbatim:workspace.copyLabel(review.source))
            Text(verbatim:review.original + " · " + String(review.bytes) + " B")
            DesktopSectionHeader(L10n.text("Create a new copy"))
            Text(verbatim:workspace.copyLabel(review.target,saving:true))
            Text(verbatim:review.destination + " › " + review.name)
            Text(L10n.text("The workspace host will transfer this file once. The original stays in place. A name conflict stops the copy."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
    }
}

enum FileCopyMessage {
    static func text(_ status: FileCopyStatus) -> String {
        switch status {
        case .waiting: L10n.text("Waiting for review")
        case .reading: L10n.text("Reading the selected file…")
        case .writing: L10n.text("Saving and verifying the copy…")
        case .verified: L10n.text("Copy verified at the destination. Cloud sync is not confirmed.")
        case .cancelled: L10n.text("File copy cancelled.")
        case .conflict: L10n.text("A name or version conflict stopped the copy. Refresh both locations or choose another name.")
        case .expired: L10n.text("The selection expired or changed. Review the resource and choose again.")
        case .denied: L10n.text("Check read, transfer and write access for both locations.")
        case .offline: L10n.text("Check the selected device or service connection before copying.")
        case .locked: L10n.text("Unlock the selected Mac and try again.")
        case .unavailable: L10n.text("This location cannot copy files right now.")
        case .limit: L10n.text("Check free space and the 192 KiB copy limit.")
        case .busy: L10n.text("Too many copy requests. Wait a minute and try again.")
        case .timeout: L10n.text("The file request timed out before writing.")
        case .failed: L10n.text("The file could not be read. Refresh the selection.")
        case .partial: L10n.text("Copy partially completed. Check the destination before continuing.")
        case .unknown: L10n.text("Copy outcome unknown. Check the destination before trying again.")
        }
    }
}
