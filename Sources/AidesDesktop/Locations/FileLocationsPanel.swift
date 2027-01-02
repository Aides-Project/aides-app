import AidesCore
import SwiftUI

/// Locations and the original organizer never share a form, result or script.
struct FileLocationsPanel<Organizer: View, Management: View>: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let page: FilesPage
    let showSource: (String) -> Void
    @ViewBuilder let organizer: () -> Organizer
    @ViewBuilder let management: () -> Management

    var body: some View {
        FilePageModes(page: page, organizer: organizer, management: management) {
            if let session = ChatSession(workspace), let id = workspace.currentWorkspaceID,
                      let area = client.area, let device = session.device,
                      client.catalog?["workspaceID"] == .string(id.uuidString) {
                let scope = LocationScope(workspace:id,area:area,project:client.project,
                                          grapher:page == .grapher ?
                                            .init(page:binding.fieldID,connector:binding.text("connector")) : nil)
                LocationsContent(workspace:workspace,title:client.entryTitle(binding),
                                 showSource:showSource) {
                    let model = FileLocationSession(scope:scope,client:client,device:device,connected:{
                        ChatSession(workspace) == session && workspace.currentWorkspaceID == id &&
                            client.filesPage(binding) == page
                    },send:{ call, waitingForApple in
                        try await workspace.authenticated().post(["file-locations"], body:call, waitingForApple:waitingForApple)
                    })
                    model.link(workspace.fileLocationReviews,lease:WorkspaceRouteLease(workspace),browser:binding)
                    return model
                }.id(session).id(binding.fieldID)
            } else {
                WorkspacePageLayout(client.entryTitle(binding)) { EmptyView() } content: {
                    ComponentPageScroll {
                        Text(FileLocationStatus.unavailable.locationNotice).foregroundStyle(DesktopSecondary())
                    }
                }
            }
        }
    }
}

/// Locations and Organize have independent scrolling and loading lifetimes,
/// while their mode switch and the installation control keep the same owner.
struct FilePageModes<Organizer: View, Management: View, Locations: View>: View {
    let page: FilesPage
    @ViewBuilder let organizer: () -> Organizer
    @ViewBuilder let management: () -> Management
    @ViewBuilder let locations: () -> Locations
    @ViewState private var organizing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if organizing && page == .organizer {
                organizer()
            } else {
                locations()
            }
            ComponentPageFooter {
                if page == .organizer {
                    Picker(L10n.text("Files"),selection:$organizing) {
                        Text(L10n.text("Locations")).tag(false)
                        Text(L10n.text("Organize files")).tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    .accessibilityIdentifier("file-page-mode")
                }
                management()
            }
        }
        .desktopUIFont(.body)
        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("files-page")
    }
}

struct LocationsContent: View {
    let workspace: Workspace
    let title: String
    var showSource: ((String) -> Void)? = nil
    let makeSession: () -> FileLocationSession
    @ViewState private var model: FileLocationSession?
    @Environment(\.desktopTypography) private var typography

    var body: some View {
        WorkspacePageLayout(title, id: "component-header") {
            if let model, model.current { actions(model) }
        } content: {
            if let model, model.current {
                VStack(alignment:.leading,spacing:12) {
                    if let notice = model.notice {
                        Text(verbatim:notice).desktopUIFont(.callout)
                            .fixedSize(horizontal:false,vertical:true).accessibilityIdentifier("location-notice")
                    }
                    if model.canReopen {
                        Button(L10n.text("Open approval")) { model.reopen() }
                            .buttonStyle(.desktopFlat)
                            .accessibilityIdentifier("location-open-approval")
                    }
                    if model.busy { progress(model) }
                    GeometryReader { geometry in
                        let compact = geometry.size.width < 620 + max(0,typography.uiSize - 13) * 22
                        HStack(alignment:.top,spacing:14) {
                            if !compact || model.directory == nil {
                                sidebar(model).frame(maxWidth:compact ? .infinity : 218 + max(0,typography.uiSize - 13) * 6)
                            }
                            if !compact { Divider() }
                            if let directory = model.directory {
                                FileLocationBrowser(workspace:workspace,model:model,directory:directory,
                                                    compact:compact,showSource:showSource)
                            } else if !compact && !model.locations.isEmpty {
                                VStack(spacing:10) {
                                    Image(systemName:"folder").desktopUIFont(.largeTitle)
                                    Text(L10n.text("Select a location to browse its authorized files."))
                                        .multilineTextAlignment(.center)
                                }.foregroundStyle(DesktopSecondary()).frame(maxWidth:.infinity,maxHeight:.infinity)
                            }
                        }
                        .disabled(model.locked)
                    }
                }
                .padding(.horizontal, WorkspacePageMetrics.horizontalInset)
                .padding(.top, 14)
                .padding(.bottom, 18)
                .modifier(LocationSheets(workspace:workspace,model:model))
                .task(id:model.deadline) {
                    guard let deadline = model.deadline else { return }
                    do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
                    model.expire(deadline)
                }
                .task(id:model.pending?.id) {
                    guard model.directory != nil, let review = model.pending else { return }
                    while !Task.isCancelled && model.pending?.id == review.id {
                        do { try await Task.sleep(for:.seconds(2)) } catch { return }
                        await model.pickup(review)
                    }
                }
            } else if model == nil {
                ProgressView().controlSize(.small).padding(20)
            } else {
                Text(FileLocationStatus.unavailable.locationNotice).foregroundStyle(DesktopSecondary()).padding(20)
            }
        }
        .privacySensitive()
        .task {
            let active = makeSession()
            model = active
            active.reload()
            while !Task.isCancelled && active.current {
                do { try await Task.sleep(for:.seconds(6)) } catch { return }
                await active.revalidate()
            }
        }
        .onDisappear { model?.leave(); model = nil }
    }

    private func actions(_ model: FileLocationSession) -> some View {
        Group {
            if let ref = (model.location ?? model.locations.first)?.reference {
                FileCopyInboxButton(workspace:workspace,reference:ref)
            }
            Button { model.reload() } label: {
                Label(L10n.text("Refresh locations"),systemImage:"arrow.clockwise")
            }.keyboardShortcut("r",modifiers:.command).help(L10n.text("Refresh locations"))
        }
        .labelStyle(.iconOnly).buttonStyle(DesktopIconButtonStyle()).disabled(model.locked)
    }

    private func progress(_ model: FileLocationSession) -> some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(model.action == .download ? L10n.text("Downloading on the selected Mac…") : L10n.text("In progress"))
                .desktopUIFont(.callout)
            Spacer()
            if model.pending == nil && (model.action == nil || [.browse,.download,.details,.preview,.versions].contains(model.action)) {
                Button(L10n.text("Cancel")) { model.cancel() }
                    .buttonStyle(.desktopFlat).keyboardShortcut(.cancelAction)
            }
        }
    }

    private func sidebar(_ model: FileLocationSession) -> some View {
        ScrollView {
            LazyVStack(alignment:.leading,spacing:6) {
                Text(L10n.text("Locations")).desktopUIFont(.headline)
                if model.locations.isEmpty && !model.busy {
                    if model.notice == nil { Text(FileLocationStatus.empty.locationNotice).foregroundStyle(DesktopSecondary()) }
                }
                ForEach(LocationSection.sections(model.locations,workspace:workspace)) { group in
                    Label(group.title,systemImage:group.symbol).desktopUIFont(.sidebarGroup,weight:.semibold)
                        .foregroundStyle(DesktopSecondary()).padding(.top,8)
                    ForEach(group.rows) { location in
                        LocationButton(selected:model.location?.id == location.id,icon:"folder",name:location.root,
                                       caption:location.explanation(among: group.rows)) { model.open(location) }
                    }
                }
            }.padding(2)
        }
        .accessibilityElement(children:.contain).accessibilityIdentifier("files-locations")
    }
}

extension FileLocationSession {
    /// Also check at the instant of a click, before the expiry task next runs.
    var canReadPreview: Bool {
        guard current, let deadline, deadline > .now, let location, let selected else { return false }
        return location.status == .available && locations.contains(location) &&
            directory?.items.contains(selected) == true
    }
}

private struct LocationSheets: ViewModifier {
    let workspace: Workspace
    @Bindable var model: FileLocationSession

    func body(content: Content) -> some View {
        content
            .sheet(item:Binding(get:{ model.presentedReview },set:{ [shown = model.presentedReview] value in
                if value == nil, let shown { model.decide(shown,allow:nil) }
            })) { review in
                if model.presentedReview?.presentation == review.presentation {
                    ComponentApprovalSheet(source:review.caption,summary:review.detail.text("summary"),
                        detail:review.detail["review"],devices:DecisionDevices(review.detail).labels(in:workspace,reviewing:true),
                        cancelEffect:.leavePending) {
                            model.decide(review,allow:$0)
                        }
                        .id(review.presentation)
                }
            }
            .sheet(item:$model.preview) { value in
                ComponentFilePreviewSheet(item:value,host:model.location?.owner(workspace) ?? "",
                                          active:model.canReadPreview && model.preview?.id == value.id,server:nil)
                    .managementSheetSize()
            }
            .sheet(item:$model.content) { value in
                ComponentContentSheet(item:value,label:model.location?.owner(workspace) ?? "") {
                    model.canReadPreview && model.content?.id == value.id
                }
                .managementSheetSize()
            }
    }
}

struct LocationSection: Identifiable {
    struct Key: Hashable {
        let device: UUID?
        let provider: FileLocationProvider
        let account: String?
    }
    let id: Key
    let title: String
    let symbol: String
    let rows: [FileLocation]

    @MainActor static func sections(_ locations:[FileLocation],workspace:Workspace) -> [Self] {
        let groups = Dictionary(grouping:locations) { Key(device:$0.device,provider:$0.provider,account:$0.account) }
        return groups.compactMap { key, rows -> Self? in
            guard let first = rows.first else { return nil }
            return Self(id:key,title:first.owner(workspace),
                        symbol:key.device.map { workspace.deviceSymbol($0) } ?? "cloud",
                        rows:rows.sorted { $0.root.localizedStandardCompare($1.root) == .orderedAscending })
        }.sorted { lhs,rhs in
            if lhs.title == rhs.title { return lhs.id.provider.rawValue < rhs.id.provider.rawValue }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }
}

extension FileLocation {
    @MainActor func owner(_ workspace: Workspace) -> String {
        let source = switch provider {
        case .host: L10n.text("Workspace host")
        case .apple: L10n.text("Selected Mac")
        case .onedrive: "OneDrive"
        case .dropbox: "Dropbox"
        case .webdav: "WebDAV"
        case .googledrive: "Google Drive"
        }
        if let device, provider == .apple || (provider == .host && workspace.files.board.host == device) {
            return workspace.deviceLabel(device)
        }
        let name = device.map { source + " (" + workspace.deviceLabel($0) + ")" } ?? source
        return [name, account].compactMap { $0 }.joined(separator:"\n")
    }

    func explanation(among rows: [FileLocation]) -> String {
        let peers = rows.filter { $0.name == name && $0.root == root }
        var parts = [String]()
        if peers.count > 1 {
            parts.append(name + " [" + ResourceNotice.shortID(id.binding, among: peers.map { $0.id.binding }) + "]")
        } else if name != root { parts.append(name) }
        if status != .available { parts.append(status.locationNotice) }
        return parts.joined(separator:"\n")
    }
}

struct LocationButton: View {
    let selected: Bool
    let icon: String
    let name: String
    let caption: String
    let action: () -> Void
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        Button(action:action) {
            HStack(alignment:.firstTextBaseline,spacing:8) {
                Image(systemName:icon).accessibilityHidden(true)
                VStack(alignment:.leading,spacing:3) {
                    Text(verbatim:name).desktopUIFont(.body,weight:selected ? .semibold : .regular)
                        .lineLimit(2).truncationMode(.middle)
                    if !caption.isEmpty {
                        Text(verbatim:caption).desktopUIFont(.caption)
                            .foregroundStyle(selected ? palette.selection.foreground : palette.secondary.color)
                    }
                }
                .frame(maxWidth:.infinity,alignment:.leading).multilineTextAlignment(.leading)
                if selected { Image(systemName:"checkmark").accessibilityHidden(true) }
            }
            .padding(8)
            .foregroundStyle(selected ? palette.selection.foreground : palette.text.color)
            .background(selected ? palette.selection.background : .clear,in:.rect(cornerRadius:DesktopSurface.rowRadius))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(caption.isEmpty ? name : name + "\n" + caption)
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(Text(verbatim: caption))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
