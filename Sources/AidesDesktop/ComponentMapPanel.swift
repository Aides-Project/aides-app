import AidesCore
import SwiftUI

struct ComponentMapPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    @ViewState private var session: ComponentMapSession?
    @ViewState private var restart = UUID()
    @ViewState private var problem: String?

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(verbatim:title).desktopUIFont(.title2,weight:.semibold)
                Spacer()
                ComponentSourceButton(workspace: workspace, client: client, binding: binding)
                Button { restart = UUID() } label: {
                    Label(L10n.text("Reload"),systemImage:"arrow.clockwise")
                }.buttonStyle(DesktopIconButtonStyle()).labelStyle(.iconOnly).help(L10n.text("Reload"))
                    .disabled(session?.locked == true && session?.current == true)
            }
            if ChatSession(workspace) == nil {
                Text(L10n.text("Offline")).foregroundStyle(DesktopSecondary())
            } else if let session, session.current {
                let device = workspace.deviceLabel(session.target)
                ReviewField(title: L10n.text("Execution Mac"), value: device)
                Text(L10n.text("Requests use the selected Mac. This Mac displays the Apple map."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                ComponentMapForm(workspace:workspace,session:session)
                    .id(ObjectIdentifier(session))
            } else if session != nil || problem != nil {
                Text(problem ?? L10n.text("Review required")).foregroundStyle(DesktopWarning())
            } else { ProgressView().controlSize(.small) }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .task(id:ChatSession(workspace)) { await load() }
        .id(restart)
        .onChange(of:session?.current) { if $1 == false { session?.close() } }
        .onDisappear { session?.close(); session = nil }
    }

    private func load() async {
        session?.close()
        session = nil
        problem = nil
        guard let context = ChatSession(workspace), let device = context.device else {
            problem = L10n.text("Device unavailable. Check access and reconnect.")
            return
        }
        let epoch = client.epoch
        do {
            let response = try await client.pageRequest("page",binding:binding)
            let item = client.installations.first(where:{ $0["id"] == binding["installation"] })
            let page = try ComponentPage(response["page"] ?? .null,tables:item?["locales"]?.objectValue ?? [:],
                                         preferences:client.componentPreferences)
            try Task.checkCancellation()
            guard epoch == client.epoch else { throw ComponentPagePresentation.ReviewRequired() }
            let next = try ComponentMapSession(client:client,binding:binding,page:page,origin:device) { [workspace] target in
                context == ChatSession(workspace) &&
                    workspace.state.devices.contains { $0.id == device } &&
                    workspace.state.devices.contains { $0.id == target }
            }
            guard next.current else {
                throw ComponentPagePresentation.ReviewRequired()
            }
            session = next
        } catch {
            if !Task.isCancelled { problem = AppleBindingSummary.loadFailure(error) }
        }
    }
}

struct ComponentMapForm: View {
    let workspace: Workspace
    @Bindable var session: ComponentMapSession
    @FocusState private var searching: Bool
    @ViewState private var latitude = ""
    @ViewState private var longitude = ""
    private var draft: MapDraft { session.draft }
    private var routes: Bool { session.operations.contains("route") }
    private var entered: MapPoint? { MapPoint.manual(latitude,longitude) }

    private func label(_ key: String, _ fallback: LocalizedText) -> String {
        session.page.copy.message("ui.maps." + key) ?? L10n.text(fallback)
    }

    private func action(_ key: String, _ title: String) -> some View {
        Button(title) { session.perform(key) }
            .disabled(draft.input(key) == nil || (key == "open" && session.uncertain))
            .accessibilityIdentifier("map-" + key)
    }

    private func choose(_ point: MapPoint) {
        guard !session.locked else { return }
        session.draft.choose(point)
        latitude = ""
        longitude = ""
    }

    var body: some View {
        let node = session.page.controls.first
        VStack(alignment:.leading,spacing:12) {
            Text(verbatim:session.page.localize(node?.text("title") ?? "")).desktopUIFont(.headline)
            if let message = session.message { Text(message).desktopUIFont(.callout) }
            if session.busy { ProgressView().controlSize(.small) }
            if !session.operations.isDisjoint(with:["search","geocode"]) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                    TextField(label("query", "Find a place or address"), text: $session.draft.query)
                        .focused($searching).accessibilityIdentifier("map-query")
                    DesktopClearSearch(text: $session.draft.query) { searching = true }
                        .accessibilityIdentifier("map-query-clear")
                }.desktopInput(.search)
                ViewThatFits(in:.horizontal) {
                    HStack { searchActions }.fixedSize(horizontal:true,vertical:false)
                    VStack(alignment:.leading) { searchActions }
                }
            }
            if routes {
                DesktopPicker(L10n.text("Select a point for"), selection: $session.draft.endpoint, options: [
                    .init(.from, label("from", "Route start")),
                    .init(.to, label("to", "Destination"))
                ])
            }
            if session.operations.contains("locate") {
                action("locate",L10n.text("Use current location on \(workspace.deviceLabel(session.target))"))
            }
            ViewThatFits(in:.horizontal) {
                HStack { manualFields }
                VStack(alignment:.leading) { manualFields }
            }
            if !latitude.trimmed.isEmpty && !longitude.trimmed.isEmpty && entered == nil {
                Text(L10n.text("Enter latitude from −90 to 90 and longitude from −180 to 180."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            if let point = draft.from { ReviewField(title: L10n.text("Route start"), value: point.label).monospacedDigit() }
            if let point = draft.to { ReviewField(title: L10n.text("Destination"), value: point.label).monospacedDigit() }
            if routes {
                DesktopPicker(L10n.text("Travel mode"), selection: $session.draft.mode, options: [
                    .init("walking", label("walking", "Walking")),
                    .init("driving", label("driving", "Driving"))
                ])
                action("route",label("route","Preview route"))
            }
            if session.operations.contains("open") {
                action("open",L10n.text("Open destination in Apple Maps"))
            }
            AppleMapSurface(places:draft.places,route:draft.route,from:draft.from,to:draft.to,
                            choose:choose,centerLabel:label("center","Choose map center"),
                            chooseLabel:label("choose","Choose point"))
            Button(label("clear","Clear map")) { session.clear(); latitude = ""; longitude = "" }
        }
        .buttonStyle(.desktopFlat)
        .desktopUIFont(.body)
        .disabled(session.locked)
        .preference(key: SettingsDraftKey.self, value: !latitude.isEmpty || !longitude.isEmpty)
        .preference(key: SettingsBusyKey.self, value: session.pending != nil || session.busy)
        .privacySensitive()
        .accessibilityElement(children:.contain)
        .accessibilityLabel(session.page.localize(node?["accessibility"]?.stringValue ?? node?.text("title") ?? ""))
        .environment(\.layoutDirection,session.page.copy.direction)
        .environment(\.locale,Locale(identifier:session.page.copy.languages.first ?? "en"))
        .task(id:session.expires) {
            guard let deadline = session.expires else { return }
            do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
            session.expire(at:deadline)
        }
        .sheet(isPresented:Binding(get:{ session.pending != nil },set:{ shown in
            if !shown, let pending = session.pending { session.decide(pending,allow:false) }
        })) {
            if let pending = session.pending {
                ComponentApprovalSheet(source:session.client.pagePresentation(session.binding).label,
                    summary:pending.text("summary"),detail:pending["review"],
                    devices:DecisionDevices(pending).labels(in:workspace,reviewing:true)) { choice in
                        session.decide(pending,allow:choice == true)
                    }.interactiveDismissDisabled()
                    .task { await session.pickup(pending) }
            }
        }
    }

    @ViewBuilder private var searchActions: some View {
        if session.operations.contains("search") { action("search",label("search","Search places")) }
        if session.operations.contains("geocode") { action("geocode",label("geocode","Find address")) }
    }

    @ViewBuilder private var manualFields: some View {
        TextField(label("latitude","Latitude"),text:$latitude)
            .desktopInput().frame(minWidth:105).accessibilityIdentifier("map-latitude")
        TextField(label("longitude","Longitude"),text:$longitude)
            .desktopInput().frame(minWidth:105).accessibilityIdentifier("map-longitude")
        Button(label("select","Use coordinates")) { if let entered { choose(entered) } }
            .disabled(entered == nil).accessibilityIdentifier("map-manual")
    }
}
