import AidesCore
import SwiftUI

struct LocationSortPicker: View {
    @Binding var sort: LocationSort
    var filesOnly = false

    static func options(filesOnly: Bool) -> [DesktopOption<LocationSort>] {
        var items = [DesktopOption(LocationSort.name, L10n.text("Name"))]
        if !filesOnly { items.append(DesktopOption(.kind, L10n.text("Kind"))) }
        items.append(DesktopOption(.size, L10n.text("Size")))
        return items
    }

    var body: some View {
        DesktopPicker(L10n.text("Sort by"), selection: $sort, options: Self.options(filesOnly: filesOnly),
                      showsLabel: false)
            .accessibilityIdentifier("location-sort")
            .help(L10n.text("Sort by"))
    }
}

struct FileLocationBrowser: View {
    let workspace: Workspace
    @Bindable var model: FileLocationSession
    let directory: LocationDirectory
    let compact: Bool
    let configure: () -> Void
    let showSource: ((String) -> Void)?
    @FocusState private var searching: Bool

    private var location: FileLocation { directory.location }
    private var canCreateDirectory: Bool {
        location.actions.contains(.mkdir) && directory.path.last?.actions.contains(.mkdir) != false &&
            directory.moving == nil && model.selected == nil
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            navigation
            if location.status != .available {
                if let issue = model.accountIssue {
                    AccountAccessNotice(workspace:workspace,issue:issue)
                }
                Button(L10n.text("Area Settings"),action:configure)
            } else if let selected = model.selected {
                ScrollView {
                    detail(selected).frame(maxWidth:.infinity,alignment:.leading)
                }
            } else {
                if let source = directory.moving { moveBar(source) }
                if model.editing == .mkdir { editName }
                else { toolbar }
                if location.provider == .googledrive {
                    Text(L10n.text("Only authorized files are shown.")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
                if directory.partial {
                    Label(L10n.text("Some results are incomplete."),systemImage:"exclamationmark.triangle")
                        .foregroundStyle(DesktopWarning())
                }
                rows
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
        .buttonStyle(.desktopFlat)
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("files-browser")
    }

    private var navigation: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Button(action:back) {
                    Label(compact && directory.path.isEmpty && model.selected == nil ? L10n.text("Locations") :
                            L10n.text("Back"),systemImage:"chevron.left")
                }
                .keyboardShortcut(.upArrow,modifiers:.command)
                Text(verbatim:location.owner(workspace)).desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
            }
            ScrollView(.horizontal) {
                HStack(spacing:6) {
                    crumb(location.root,depth:0)
                    ForEach(Array(directory.path.enumerated()),id:\.element.id) { index, folder in
                        Image(systemName:"chevron.right").desktopUIFont(.caption).foregroundStyle(.secondary)
                        crumb(folder.name,depth:index+1)
                    }
                }.padding(2)
            }.scrollIndicators(.automatic)
        }
    }

    private func crumb(_ name:String,depth:Int) -> some View {
        Button { model.browse(depth:depth) } label: {
            Text(verbatim:name).lineLimit(1).truncationMode(.middle).frame(maxWidth:230)
        }
        .buttonStyle(.plain)
        .help(name)
        .disabled(location.status != .available)
        .desktopUIFont(.body,weight:depth == directory.path.count ? .semibold : .regular)
    }

    private func back() {
        if model.selected != nil { model.select(nil) }
        else if !directory.path.isEmpty { model.browse(depth:directory.path.count-1) }
        else { model.closeDirectory() }
    }

    private var toolbar: some View {
        HStack(spacing:6) {
            HStack {
                Image(systemName:"magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                TextField(L10n.text("Search this folder"),text:$model.search)
                    .focused($searching)
                    .onSubmit { model.browse() }
                    .accessibilityLabel(L10n.text("Search this folder"))
                    .accessibilityIdentifier("location-search")
                DesktopClearSearch(text:$model.search) { model.browse(); searching = true }
            }.desktopInput(.search)
            Button { model.browse() } label: {
                Label(L10n.text("Search this folder"),systemImage:"arrow.right.circle")
            }
            .keyboardShortcut("f",modifiers:[.command,.option]).help(L10n.text("Search this folder"))
            LocationSortPicker(sort: $model.sort)
            if canCreateDirectory {
                Button { model.draft = ""; model.editing = .mkdir } label: {
                    Label(L10n.text("New folder"),systemImage:"folder.badge.plus")
                }.help(L10n.text("New folder"))
            }
        }
        .labelStyle(.iconOnly).buttonStyle(DesktopIconButtonStyle())
    }

    private var rows: some View {
        let items = model.sort.order(directory.items)
        return ScrollView {
            LazyVStack(alignment:.leading,spacing:3) {
                if !model.busy && items.isEmpty && !directory.partial {
                    Text(emptyMessage).foregroundStyle(DesktopSecondary()).padding(.vertical,10)
                }
                ForEach(items) { item in
                    let isFolder = item.kind == "folder"
                    HStack(spacing:4) {
                        LocationButton(selected:false,icon:isFolder ? "folder" : item.kind == "package" ? "shippingbox" : "doc",
                                       name:item.name,caption:LocationText.metadata(item)) {
                            if isFolder { model.browse(folder:item) }
                            else { model.select(item) }
                        }
                        .disabled(directory.moving != nil && !isFolder)
                        if isFolder && directory.moving == nil {
                            Button { model.select(item) } label: {
                                Label(L10n.text("Details"),systemImage:"info.circle")
                            }
                            .labelStyle(.iconOnly).buttonStyle(DesktopIconButtonStyle())
                            .accessibilityLabel(Text(verbatim:ccText("Details for \(item.name)", "查看 \(item.name) 的详情")))
                        }
                    }
                }
                if directory.next != nil {
                    Button(L10n.text("Load more")) { model.browse(more:true) }
                }
            }.padding(2)
        }
        .id(directory.path.last?.id ?? location.id.revision)
        .disabled(model.editing != nil)
    }

    private var emptyMessage: String {
        if directory.next != nil { return L10n.text("No matches on this page. Load more to continue.") }
        if !directory.query.isEmpty || location.provider == .googledrive { return L10n.text("No matching authorized files.") }
        return L10n.text("This folder is empty.")
    }

    private func moveBar(_ item: FileLocationItem) -> some View {
        VStack(alignment:.leading,spacing:6) {
            Text(L10n.text("Choose a folder in this location. Existing files won’t be replaced."))
            Text(verbatim:item.name).desktopUIFont(.headline)
            SettingsActions {
                Button(L10n.text("Cancel")) { model.move(nil) }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Move here…")) { model.perform(.move) }
                    .buttonStyle(.desktopFlatProminent).disabled(directory.path.isEmpty)
            }
        }
    }

    private var editName: some View {
        VStack(alignment:.leading,spacing:8) {
            TextField(L10n.text("Name"),text:$model.draft).desktopInput()
            SettingsActions {
                Button(L10n.text("Cancel")) { model.editing = nil; model.draft = "" }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Review…")) {
                    if let action = model.editing { model.perform(action) }
                }
                .buttonStyle(.desktopFlatProminent)
                .disabled(!LocationDirectory.validName(model.draft) || model.draft == model.selected?.name)
            }
        }
    }

    private func detail(_ item: FileLocationItem) -> some View {
        VStack(alignment:.leading,spacing:12) {
            Text(verbatim:item.name).desktopUIFont(.title3,weight:.semibold)
                .textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
            Text(verbatim:LocationText.metadata(item)).foregroundStyle(DesktopSecondary())
            if let issue = LocationText.issue(item) { Text(issue).desktopUIFont(.callout) }
            if model.editing == .rename {
                editName
            } else {
                if item.actions.contains(.preview) {
                    if model.previewPages > 1 {
                        Stepper(L10n.text("Page \(model.previewPage) of \(model.previewPages)"),
                                value:$model.previewPage,in:1...model.previewPages)
                    }
                    Button(location.provider == .apple ? L10n.text("Quick Look on selected Mac…") : L10n.text("Preview")) {
                        model.perform(.preview)
                    }.buttonStyle(.desktopFlatProminent)
                }
                FileCopyButton(workspace:workspace,source:location,item:item)
                if item.actions.contains(.download) {
                    Button(L10n.text("Download to selected Mac…")) { model.perform(.download) }
                }
                if item.actions.contains(.reveal) {
                    Button(L10n.text("Show in Finder…")) { model.perform(.reveal) }
                }
                if item.actions.contains(.open) {
                    Button(L10n.text("Open on selected Mac…")) { model.perform(.open) }
                }
                if item.actions.contains(.grapher) {
                    Button(L10n.text("Open in Grapher")) { model.perform(.grapher) }
                }
                if item.actions.contains(.details) {
                    Button(L10n.text("Check file details")) { model.perform(.details) }
                }
                if item.actions.contains(.rename) {
                    Button(L10n.text("Rename…")) { model.draft = item.name; model.editing = .rename }
                }
                if item.actions.contains(.move) {
                    Button(L10n.text("Move within this location…")) { model.move(item) }
                }
                if item.actions.contains(.versions) {
                    Button(L10n.text("Version history")) { model.perform(.versions) }
                    if let versions = model.versions {
                        if versions.isEmpty { Text(L10n.text("No versions available.")) }
                        ForEach(versions.indices,id:\.self) { index in
                            let value = versions[index]
                            SettingsDetail(value.name, value: LocationText.metadata(value))
                        }
                    }
                }
                if let showSource, model.sourceView != nil {
                    Button(L10n.text("Open source view")) {
                        if let target = model.sourceView { showSource(target) }
                    }
                    if location.provider == .googledrive && item.size == nil && item.kind == "file" {
                        Text(L10n.text("Check export options for authorized documents in the Google Drive view."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                }
                if item.actions.isDisjoint(with:[.preview,.open,.grapher,.download]) && item.kind != "folder" {
                    Text(L10n.text("Preview is unavailable for this file or access level."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
            }
        }.padding(2)
    }
}
