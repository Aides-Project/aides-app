import AidesCore
import SwiftUI

struct DatasetSharingSettings: View {
    let areas: [Area]
    let client: ComponentClient
    let revision: Int
    @Binding var confirmation: ComponentConfirmation?
    @ViewState private var choices: [ComponentJSON] = []
    @ViewState private var incoming: [ComponentJSON] = []
    @ViewState private var outgoing: [ComponentJSON] = []
    @ViewState private var selected = ""
    @ViewState private var target = ""
    @ViewState private var fields = Set<String>()
    @ViewState private var seconds = 3600
    @ViewState private var opened: Preview?
    @ViewState private var unavailable = false

    private struct Preview: Identifiable {
        let id: String
        let title: String
        let fields: [String]
        let expiry: Date
    }

    private var destinations: [Area] { areas.filter { $0.id != client.area } }
    private var choice: ComponentJSON? { choices.first { key($0) == selected } }
    private func key(_ item: ComponentJSON) -> String { item.text("dataset") + "/" + item.text("collection") }
    private func name(_ id:String) -> String {
        areas.first { $0.id.uuidString == id }?.name ?? L10n.text("Unknown Area")
    }
    private func label(_ item: ComponentJSON) -> String {
        let title = client.datasets.first { $0.fieldID == item.text("dataset") }?.fieldName ?? ""
        return title + " · " + item.text("collection") + " · " + String(item.text("dataset").prefix(8))
    }
    private func expiry(_ item: ComponentJSON) -> Date {
        Date(timeIntervalSince1970:TimeInterval(item["expires"]?.intValue ?? 0))
    }

    var body: some View {
        Section {
            if unavailable {
                Text(L10n.text("Sharing is unavailable.")).foregroundStyle(.secondary)
            } else if !choices.isEmpty && !destinations.isEmpty {
                DisclosureGroup(L10n.text("Share selected fields…")) {
                    Picker(L10n.text("Collection"), selection:$selected) {
                        Text(L10n.text("None")).tag("")
                        ForEach(choices.indices,id:\.self) { i in Text(label(choices[i])).tag(key(choices[i])) }
                    }.onChange(of:selected) { fields.removeAll() }.desktopSelectionControl()
                    Picker(L10n.text("Share with Area"), selection:$target) {
                        Text(L10n.text("None")).tag("")
                        ForEach(destinations) { area in
                            Text(area.name + " · " + String(area.id.uuidString.prefix(8))).tag(area.id.uuidString)
                        }
                    }.desktopSelectionControl()
                    Picker(L10n.text("Duration"),selection:$seconds) {
                        Text(L10n.text("15 minutes")).tag(900)
                        Text(L10n.text("1 hour")).tag(3600)
                        Text(L10n.text("1 day")).tag(86400)
                        Text(L10n.text("7 days")).tag(604800)
                    }.desktopSelectionControl()
                    if let choice {
                        Text(L10n.text("Choose up to 16 fields.")).desktopUIFont(.caption)
                        ForEach(choice.strings("fields"), id:\.self) { field in
                            Toggle(field,isOn:Binding(get:{ fields.contains(field) },set:{ enabled in
                                if enabled { fields.insert(field) } else { fields.remove(field) }
                            })).disabled(fields.count >= 16 && !fields.contains(field))
                        }
                        Button(L10n.text("Share")) { review(choice) }
                            .disabled(fields.isEmpty || !destinations.contains { $0.id.uuidString == target })
                    }
                }
            } else if outgoing.isEmpty && incoming.isEmpty {
                Text(L10n.text("No shareable fields")).foregroundStyle(.secondary)
            }
            ForEach(outgoing,id:\.fieldID) { item in
                VStack(alignment:.leading) {
                    Text(label(item) + " → " + name(item.text("target")))
                    detail(item)
                    Button(L10n.text("Stop sharing"),role:.destructive) { revoke(item) }
                }
            }
            if !incoming.isEmpty { Text(L10n.text("Shared with this Area")).desktopUIFont(.headline) }
            ForEach(incoming,id:\.fieldID) { item in
                VStack(alignment:.leading) {
                    Text(name(item.text("source")) + " · " + String(item.fieldID.prefix(8)))
                    detail(item)
                    Button(L10n.text("View shared records")) {
                        opened = Preview(id:item.fieldID,title:name(item.text("source")),
                            fields:item.strings("fields"),expiry:expiry(item))
                    }
                }
            }
        } header: {
            DesktopSectionHeader(L10n.text("Read-only sharing"))
        }
        .task(id:revision) { await load() }
        .onDisappear { opened = nil }
        .sheet(item:$opened) { item in
            SharedRows(client:client,id:item.id,title:item.title,fields:item.fields,expiry:item.expiry)
        }
    }

    private func detail(_ item: ComponentJSON) -> some View {
        Text(item.strings("fields").joined(separator:", ") + " · " + L10n.text("Expires") + " " + expiry(item).formatted(.dateTime.year().month().day().hour().minute().locale(L10n.locale)))
            .desktopUIFont(.caption).foregroundStyle(.secondary)
    }

    private func load() async {
        guard let area = client.area else { return }
        while !Task.isCancelled {
            do {
                let payload = try await client.requestData("shares",["area":.string(area.uuidString)])
                guard payload["revision"]?.intValue == revision else { await client.refresh(force:true); return }
                choices = payload.items("available")
                incoming = payload.items("incoming")
                outgoing = payload.items("outgoing")
                guard let end = (incoming + outgoing).map(expiry).min() else { return }
                try await Task.sleep(for:.seconds(max(0.2,end.timeIntervalSinceNow)))
                opened = nil
                incoming = []
                outgoing = []
            } catch {
                if !Task.isCancelled { unavailable = true; opened = nil; incoming = []; outgoing = [] }
                return
            }
        }
    }

    private func review(_ item:ComponentJSON) {
        guard let area = client.area else { return }
        let request:ComponentClient.Payload = ["area":.string(area.uuidString),"dataset":item["dataset"] ?? .null,
            "collection":item["collection"] ?? .null,"target":.string(target),"duration":.number(Double(seconds)),
            "fields":.array(fields.sorted().map(ComponentJSON.string))]
        let lines = [label(item) + " → " + name(target) + " · " + String(target.prefix(8)),
                     fields.sorted().joined(separator:", "), L10n.text("Expires") + " " + Date.now.addingTimeInterval(Double(seconds)).formatted(.dateTime.year().month().day().hour().minute().locale(L10n.locale)),
                     L10n.text("Current and future rows will be visible until access expires. Components and chats gain no access.")]
        confirmation = ComponentConfirmation(title:L10n.text("Share read-only access?"),summary:lines.joined(separator:"\n"),
            button:L10n.text("Share")) { try await client.changeData("share",request,at:revision) }
    }

    private func revoke(_ item:ComponentJSON) {
        guard let area = client.area else { return }
        confirmation = ComponentConfirmation(title:L10n.text("Stop sharing these fields?"),
            summary:label(item) + " → " + name(item.text("target")) + "\n" + item.strings("fields").joined(separator:", "),
            button:L10n.text("Stop sharing"),destructive:true) {
                try await client.changeData("unshare",["area":.string(area.uuidString),"share":.string(item.fieldID)],at:revision)
            }
    }
}

private struct SharedRows: View {
    let client: ComponentClient
    let id: String
    let title: String
    let fields: [String]
    let expiry: Date
    @Environment(\.dismiss) private var dismiss
    @ViewState private var offsets = [0]
    @ViewState private var data: ComponentJSON?
    @ViewState private var failed = false

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(title).desktopUIFont(.headline)
            if let data {
                if data.items("items").isEmpty { Text(L10n.text("No results")) }
                ScrollView([.horizontal,.vertical]) {
                    let rows = data.items("items")
                    Grid(alignment:.leading,horizontalSpacing:18,verticalSpacing:8) {
                        GridRow { ForEach(fields,id:\.self) { Text($0).bold() } }
                        ForEach(rows.indices,id:\.self) { index in
                            GridRow {
                                ForEach(fields,id:\.self) { field in
                                    Text(rows[index][field]?.printable ?? "—").textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
            } else if failed { Text(L10n.text("Sharing is unavailable.")) }
            else { ProgressView() }
            HStack {
                Button(L10n.text("Previous page")) { data = nil; offsets.removeLast() }.disabled(offsets.count < 2)
                Button(L10n.text("Next page")) {
                    if let offset = data?["next"]?.intValue { data = nil; offsets.append(offset) }
                }.disabled(data?["next"]?.intValue == nil)
                Spacer()
                Button(L10n.text("Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width:560,height:400)
        .task(id:offsets) {
            guard let area = client.area, let offset = offsets.last else { return }
            do {
                failed = false
                let result = try await client.requestData("shares",["area":.string(area.uuidString),"share":.string(id),
                                                               "offset":.number(Double(offset))])
                guard !Task.isCancelled, expiry > .now else { return }
                data = result
            } catch { if !Task.isCancelled { data = nil; failed = true } }
        }
        .task {
            try? await Task.sleep(for:.seconds(max(0,expiry.timeIntervalSinceNow)))
            if !Task.isCancelled { data = nil; dismiss() }
        }
    }
}
