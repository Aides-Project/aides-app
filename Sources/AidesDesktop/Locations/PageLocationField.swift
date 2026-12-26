import AidesCore
import SwiftUI

/// This bridge is supplied only by a live human View. The renderer cannot
/// create a client, choose a location by label or submit a page action here.
@MainActor
struct PageLocationContext {
    let workspace: Workspace
    let grant: (ComponentJSON) -> PageLocationGrant?
    let picks: PageLocationPicks
    let apply: (PageLocationGrant,String,PageLocationPicks.Pick?) -> Bool

    static func field(_ node: ComponentJSON, page: ComponentPage) -> String? {
        guard page.content["presentationVersion"]?.intValue == 4 else { return nil }
        switch node.text("type") {
        case "picker" where node.strings("fields") == ["handle","name"] && !node.fieldID.isEmpty:
            return node.fieldID
        case "list" where node["action"] == nil && node["reference"] == nil:
            // The row is kept for the ordinary inspect → approve flow.
            guard node.items("children").contains(where:{ child in
                child.text("type") == "button" &&
                page.action(child.text("action"))?["input"]?["handle"] == .string("$row.handle")
            }) else { return nil }
            return ""
        default: return nil
        }
    }
}

struct PageLocationField: View {
    let context: PageLocationContext
    let grant: PageLocationGrant
    let source: ComponentJSON
    let field, title: String
    let required: Bool
    @Binding var state: ComponentJSON
    let editor: (ComponentJSON) -> AnyView
    @ViewState private var picker: PageLocationPicker?
    @ViewState private var problem = false

    private var row: ComponentJSON? {
        guard let row = context.picks.row(grant,field:field),
              field.isEmpty || row["handle"] == state[field] else { return nil }
        return row
    }

    private func accept(_ value: PageLocationPicks.Pick?) {
        guard context.apply(grant,field,value) else { problem = true; return }
        problem = false
        if !field.isEmpty {
            state = state.updating(field,value?.row["handle"] ?? .string(""))
        }
    }

    private func open() {
        let workspace = context.workspace
        guard let session = ChatSession(workspace), session.device != nil,
              context.grant(source) == grant else { problem = true; return }
        problem = false
        picker = PageLocationPicker(grant,valid:{
            ChatSession(workspace) == session && context.grant(source) == grant
        },send:{ request in
            try await workspace.authenticated().post(["file-locations"],body:request)
        })
    }

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Text(verbatim:title + (required ? " *" : "")).desktopUIFont(.callout)
            HStack {
                Button(action:open) {
                    Label(L10n.text("Choose file"),systemImage:"folder")
                }.buttonStyle(.desktopFlat)
                if row != nil {
                    Button(L10n.text("Clear")) { accept(nil) }.buttonStyle(.desktopFlat)
                }
            }
            if let row {
                Text(verbatim:row.text("name")).desktopUIFont(.body,weight:.medium)
                    .fixedSize(horizontal:false,vertical:true)
                if field.isEmpty { editor(row) }
            }
            Text(verbatim:[L10n.text("Workspace host"),context.workspace.deviceLabel(grant.host)].joined(separator:" · "))
                .desktopUIFont(.caption).foregroundStyle(.secondary)
            if problem { Text(FileLocationStatus.denied.locationNotice).desktopUIFont(.caption).foregroundStyle(DesktopWarning()) }
        }
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("component-field-" + (field.isEmpty ? grant.source : field))
        .sheet(isPresented:Binding(get:{ picker != nil },set:{ if !$0 { picker?.clear(); picker = nil } })) {
            if let picker {
                PageLocationSheet(model:picker,host:context.workspace.deviceLabel(grant.host),title:title) { value in
                    guard self.picker === picker else { return }
                    if let value { accept(value) }
                    picker.clear()
                    self.picker = nil
                }
            }
        }
        .onDisappear { picker?.clear(); picker = nil }
    }
}

struct PageLocationSheet: View {
    @Bindable var model: PageLocationPicker
    let host, title: String
    let finish: (PageLocationPicks.Pick?) -> Void
    @ViewState private var active: Task<Void,Never>?
    @ViewState private var choice: FileLocationItem?
    @ViewState private var submitting = false
    @FocusState private var searching: Bool

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            if model.current, let directory = model.directory {
                toolbar
                results(directory)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        scope
                        if !model.current { Text(FileLocationStatus.denied.locationNotice) }
                        else if let notice = model.notice { Text(verbatim:notice) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Divider()
            SettingsActions(alignment: .trailing) {
                if model.busy { ProgressView().controlSize(.small) }
                else if model.current {
                    Button {
                        choice = nil
                        active = Task { await model.load() }
                    } label: { Label(L10n.text("Reload"),systemImage:"arrow.clockwise") }
                        .labelStyle(.iconOnly).buttonStyle(DesktopIconButtonStyle()).help(L10n.text("Reload"))
                }
                Button(L10n.text("Cancel")) { close(nil) }.buttonStyle(.desktopFlat).keyboardShortcut(.cancelAction)
                Button(L10n.text("Choose file")) {
                    guard !submitting, let choice else { return }
                    submitting = true
                    active = Task {
                        defer { submitting = false }
                        if let pick = await model.choose(choice), !Task.isCancelled { close(pick) }
                        else { self.choice = nil }
                    }
                }
                .buttonStyle(.desktopFlatProminent).keyboardShortcut(.defaultAction)
                .disabled(submitting || model.busy || !model.current || choice == nil || model.directory == nil)
            }
        }
        .padding(18)
        .managementSheetSize(SourcePanel.size(width: 464, height: 472))
        .desktopUIFont(.body).privacySensitive()
        .task {
            if model.directory == nil { await model.load() }
            while model.current && !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(6)) } catch { return }
                await model.revalidate()
                if model.directory == nil { choice = nil }
            }
        }
        .task(id:model.deadline) {
            guard let deadline = model.deadline else { return }
            do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
            if deadline == model.deadline { choice = nil; model.clear(.expired) }
        }
        .onChange(of:model.current) { if !model.current { choice = nil; model.clear(.denied) } }
        .onDisappear { active?.cancel(); model.clear() }
    }

    private func close(_ value: PageLocationPicks.Pick?) {
        active?.cancel()
        model.clear()
        finish(value)
    }

    private var scope: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopSectionHeader(title)
            Label(L10n.text("Workspace host") + " · " + host,systemImage:"desktopcomputer")
            if model.current, let location = model.directory?.location {
                Text(verbatim: [location.name, location.root].joined(separator: " · "))
                    .desktopUIFont(.callout, weight: .medium)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private var toolbar: some View {
        HStack {
            HStack {
                Image(systemName:"magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(L10n.text("Search this folder"),text:$model.search).focused($searching)
                    .onChange(of:model.search) { choice = nil }
                DesktopClearSearch(text:$model.search) { searching = true }
            }.desktopInput(.search)
            Menu {
                Picker(L10n.text("Sort by"),selection:$model.sort) {
                    Text(L10n.text("Name")).tag(LocationSort.name)
                    Text(L10n.text("Size")).tag(LocationSort.size)
                }
            } label: { Label(L10n.text("Sort by"),systemImage:"arrow.up.arrow.down") }
                .labelStyle(.iconOnly).desktopSelectionControl().help(L10n.text("Sort by"))
        }.disabled(model.busy)
    }

    private func results(_ directory: LocationDirectory) -> some View {
        let items = model.visible
        return ScrollView {
            LazyVStack(alignment:.leading,spacing:3) {
                scope.padding(.bottom, 8)
                if directory.partial { Text(FileLocationStatus.partial.locationNotice).foregroundStyle(DesktopWarning()) }
                if items.isEmpty {
                    Text(directory.next == nil ? L10n.text("No matching authorized files.") :
                            L10n.text("No matches on this page. Load more to continue."))
                        .foregroundStyle(.secondary)
                }
                ForEach(items) { item in
                    LocationButton(selected:item == choice,icon:"doc",name:item.name,caption:LocationText.metadata(item)) {
                        choice = item
                    }
                }
                if directory.next != nil {
                    Button(L10n.text("Load more")) { active = Task { await model.load(more:true) } }
                        .buttonStyle(.desktopFlat)
                }
            }.padding(2)
        }.disabled(model.busy)
    }
}
