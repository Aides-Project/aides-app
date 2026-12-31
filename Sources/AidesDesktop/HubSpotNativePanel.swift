import AidesCore
import SwiftUI

/// Mounted for one receipt. All picker and filter changes are local until a
/// button is pressed. A newly accepted read resets these unsubmitted values.
struct HubSpotNativePanel: View {
    let access: HubSpotNativeAccess
    let selection: HubSpotNativeSelection?
    let language: AppLanguage
    let perform: (HubSpotNativeRead) -> Void

    @ViewState private var picked = ""
    @ViewState private var owner = ""
    @ViewState private var start = ""
    @ViewState private var end = ""

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(verbatim: L10n.text("Portal \(access.portal)", id: "hubspot.portal", language: language)).desktopUIFont(.headline)
            Text(verbatim:access.accountLabel)
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            ViewThatFits(in:.horizontal) {
                HStack { roots }.fixedSize()
                VStack(alignment:.leading) { roots }
            }
            if !access.allowed.contains("pipelines") {
                note(L10n.lookup("hubspot.setup.pipelines", language: language))
            }
            if let selection {
                Divider()
                status(selection)
                let name = selection.read.name
                switch name {
                case "pipelines":
                    if !selection.rows.isEmpty {
                        picker(selection, L10n.lookup("hubspot.select.pipeline", language: language))
                    }
                    if let read = selection.stages(picked) {
                        if access.allowed.contains("stages") {
                            send(read, L10n.lookup("hubspot.chooseStage", language: language))
                        }
                        filters(selection,pipeline:picked,stage:"")
                    }
                case "stages":
                    if !selection.rows.isEmpty {
                        picker(selection, L10n.lookup("hubspot.select.stage", language: language))
                    }
                    filters(selection,pipeline:selection.read.input.text("pipeline"),stage:picked)
                case "deals","followup":
                    if !selection.rows.isEmpty {
                        picker(selection, L10n.lookup("hubspot.select.deal", language: language))
                        if !picked.isEmpty { details(selection,deal:picked) }
                    }
                case "activities","contacts","tasks":
                    details(selection,deal:selection.read.input.text("deal"))
                default: EmptyView()
                }
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
        .buttonStyle(.desktopFlat)
        .privacySensitive()
    }

    @ViewBuilder private var roots: some View {
        if let read = HubSpotNativeRead.root("pipelines",portal:access.portal) {
            send(read, L10n.lookup("hubspot.loadPipelines", language: language))
        }
        if let read = HubSpotNativeRead.root("due",portal:access.portal) {
            send(read, L10n.lookup("hubspot.refreshDueCount", language: language))
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
    }

    @ViewBuilder private func send(_ read: HubSpotNativeRead, _ title: String) -> some View {
        if access.allowed.contains(read.name) {
            Button(title) { perform(read) }
                .accessibilityIdentifier("hubspot-" + read.name + "-" + String(read.page))
        }
    }

    private func picker(_ selection: HubSpotNativeSelection, _ title: String) -> some View {
        DesktopPicker(title, selection: $picked, options: [
            DesktopOption("", selection.read.name == "stages"
                ? L10n.lookup("hubspot.select.allStages", language: language)
                : L10n.lookup("hubspot.select.choose", language: language))
        ] + NativeReportLabel.options(selection.rows))
        .accessibilityIdentifier("hubspot-select-" + selection.read.name)
    }

    private func field(_ title: String, text: Binding<String>, key: String) -> some View {
        TextField(title,text:text).desktopInput()
            .accessibilityLabel(title).accessibilityIdentifier("hubspot-" + key)
    }

    @ViewBuilder private func filters(_ selection: HubSpotNativeSelection, pipeline: String, stage: String) -> some View {
        let validOwner = owner.isEmpty || HubSpotNativeAccess.record(owner)
        if !access.allowed.isDisjoint(with:["deals","followup"]) {
            field(L10n.lookup("hubspot.owner.placeholder", language: language), text: $owner, key: "owner")
            if !validOwner { note(L10n.lookup("hubspot.owner.invalid", language: language)) }
            if access.allowed.contains("deals") {
                note(L10n.lookup("hubspot.closeDate.hint", language: language))
                HStack {
                    field(L10n.lookup("hubspot.closeDate.from", language: language), text: $start, key: "start")
                    field(L10n.lookup("hubspot.closeDate.through", language: language), text: $end, key: "end")
                }
                if let read = selection.search("deals",pipeline:pipeline,stage:stage,owner:owner,start:start,end:end) {
                    send(read, L10n.lookup("hubspot.showDeals", language: language))
                } else if validOwner {
                    note(L10n.lookup("hubspot.closeDate.invalid", language: language))
                }
            }
            if let read = selection.search("followup",pipeline:pipeline,stage:stage,owner:owner),
               access.allowed.contains("followup") {
                send(read, L10n.lookup("hubspot.reviewFollowUp", language: language))
                note(L10n.lookup("hubspot.reviewFollowUp.hint", language: language))
            }
        } else {
            note(L10n.lookup("hubspot.setup.deals", language: language))
        }
    }

    @ViewBuilder private func details(_ selection: HubSpotNativeSelection, deal: String) -> some View {
        Text(verbatim: L10n.text("Deal \(deal)", id: "hubspot.deal.title", language: language)).desktopUIFont(.headline)
        ViewThatFits(in:.horizontal) {
            HStack { detailButtons(selection,deal:deal) }.fixedSize()
            VStack(alignment:.leading) { detailButtons(selection,deal:deal) }
        }
        if !access.allowed.isSuperset(of:["contacts","activities","tasks"]) {
            note(L10n.lookup("hubspot.setup.relatedRecords", language: language))
        }
    }

    @ViewBuilder private func detailButtons(_ selection: HubSpotNativeSelection, deal: String) -> some View {
        if let read = selection.detail("contacts",deal:deal) {
            send(read, L10n.lookup("hubspot.deal.contacts", language: language))
        }
        if let read = selection.detail("activities",deal:deal) {
            send(read, L10n.lookup("hubspot.deal.recentActivity", language: language))
        }
        if let read = selection.detail("tasks",deal:deal) {
            send(read, L10n.lookup("hubspot.deal.openTasks", language: language))
        }
    }

    @ViewBuilder private func status(_ selection: HubSpotNativeSelection) -> some View {
        let read = selection.read, result = selection.result
        if read.input["pipeline"] != nil {
            let pipeline = read.input.text("pipeline")
            let stage = read.input.text("stage")
            let ownerID = read.input.text("owner")
            NativeReportLine {
                Text(verbatim: L10n.text("Pipeline \(pipeline)", id: "hubspot.result.pipeline", language: language))
                if !stage.isEmpty {
                    Text(verbatim: L10n.text("Stage \(stage)", id: "hubspot.result.stage", language: language))
                }
                if !ownerID.isEmpty {
                    Text(verbatim: L10n.text("Owner \(ownerID)", id: "hubspot.result.owner", language: language))
                }
            }.desktopUIFont(.callout)
        }
        if result["start"] != nil {
            let first = result.text("start"), last = result.text("end")
            Text(verbatim: L10n.text("\(first) – \(last) UTC", id: "hubspot.result.dates", language: language))
                .desktopUIFont(.callout)
        }
        if result.text("status") == "empty" {
            note(L10n.lookup("hubspot.result.empty", language: language))
        }
        if result.text("status") == "unknown" || selection.rows.contains(where:{ $0.text("followup") == "unknown" }) {
            Text(verbatim: L10n.lookup("hubspot.result.unknown", language: language))
                .foregroundStyle(DesktopWarning())
        }
        if result.text("status") == "partial" {
            Text(verbatim: read.name == "due"
                ? L10n.lookup("hubspot.result.partialCount", language: language)
                : L10n.lookup("hubspot.result.partial", language: language))
                .foregroundStyle(DesktopWarning())
        }
        if read.input["page"] != nil {
            NativeReportLine {
                if let back = selection.turn(to:read.page-1) {
                    send(back, L10n.lookup("hubspot.page.previous", language: language))
                }
                let page = read.page.formatted(.number.locale(L10n.locale))
                Text(verbatim: L10n.text("Page \(page)", id: "hubspot.page.number", language: language))
                if let next = selection.turn(to:read.page+1) {
                    send(next, L10n.lookup("hubspot.page.next", language: language))
                }
            }
        }
        if !["pipelines","due"].contains(read.name) {
            send(read, L10n.lookup("hubspot.result.refresh", language: language))
        }
        note(L10n.lookup("hubspot.result.expires", language: language))
    }
}
