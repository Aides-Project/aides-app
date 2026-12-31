import AidesCore
import SwiftUI

/// Reads go through ComponentPanel's ordinary approval, pickup and lease checks.
/// Only the native controls can choose a tenant or supply an invoice ID.
struct XeroNativePanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let page: ComponentPage
    let lease: ComponentServiceDraft
    let access: XeroNativeAccess
    @Binding var form: ComponentActionForm
    let perform: (XeroNativeRequest) -> Void

    @ViewState private var reviewUnavailable = false
    @ViewState private var editing: XeroOrganisationReview?
    @ViewState private var selectedOrganisation: ComponentJSON?
    private var tenant: String { form.fields.text("resource") }
    private var periodValid: Bool { XeroNativePeriod.valid(form.fields) }
    private var language: AppLanguage { page.copy.controlLanguage }
    private var current: Bool {
        lease.current(client,binding:binding,page:page,
            online:workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition) &&
        access == XeroNativeAccess(client,binding:binding,page:page)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(verbatim:access.accountLabel).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if access.allowed.contains("organisations") {
                Button(L10n.text("Organisations", language: language)) { perform(.read("organisations")) }
                    .accessibilityIdentifier("xero-organisations")
            }
            if access.tenants.isEmpty {
                if access.allowed.contains("organisations") {
                    Text(L10n.text("Load organisations, then review access for the one you want to use.", language: language))
                } else {
                    Text(L10n.text("Check organisation access for this account in Area Settings.", language: language))
                }
            } else {
                DesktopPicker(L10n.text("Organisation", language: language), selection: selection("resource"), options: [
                    DesktopOption("", L10n.text("Choose an organisation", language: language))
                ] + access.tenants.map { id in
                    let name = selectedOrganisation?.fieldID == id ? selectedOrganisation?.fieldName : nil
                    return DesktopOption(id, name ?? id, detail: name == nil ? nil : id)
                })
                if access.tenants.contains(tenant) {
                    controls
                }
            }
            if let result = XeroNativeResult(form), access.allowed.contains(result.operation),
               result.operation == "organisations" || access.tenants.contains(tenant) {
                Divider()
                if result.operation == "organisations" {
                    if reviewUnavailable {
                        Text(L10n.text("Access has changed. Reload organisations.", language: language))
                            .foregroundStyle(DesktopWarning())
                    }
                    organisations(result)
                }
                XeroNativeRows(result:result,language: language,allowed:access.allowed,perform:perform,
                               useWeek:{ selectWeek(result) })
            }
        }
        .buttonStyle(.desktopFlat)
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
        .sheet(item:$editing) { review in
            let session = review.session
            if current, session.isVisible(in:client), session.revision == client.revision {
                ComponentBindingEditor(workspace:workspace,client:client,revision:session.revision,
                    item:session.item,entry:session.entry,draft:review.draft)
                    .managementSheetSize()
            } else {
                Text(L10n.text("Access changed. Reload organisations.", language: language))
                    .modalBackdropDismiss()
            }
        }
        .onChange(of:client.epoch) { selectedOrganisation = nil; editing = nil }
        .onChange(of:form.result) {
            reviewUnavailable = false
            if form.result?.text("status") == "disconnected" || form.actionID == "organisations" {
                selectedOrganisation = nil
            }
        }
        .onChange(of:client.revision) { editing = nil }
    }

    private func replace(_ fields: ComponentJSON) {
        guard current else { return }
        form.clearSubmission()
        form.fields = fields.updating("page",.string("1")).updating("id",.string(""))
    }

    private func selection(_ key: String) -> Binding<String> {
        Binding(get:{ form.fields.text(key) },set:{ value in
            if key == "resource" {
                guard value.isEmpty || access.tenants.contains(value) else { return }
                if selectedOrganisation?.fieldID != value { selectedOrganisation = nil }
            }
            replace(form.fields.updating(key,.string(value)))
        })
    }

    private func date(_ key: String) -> Binding<Date> {
        Binding(get:{ XeroNativePeriod.date(form.fields.text(key)) ?? .now },
                set:{ replace(form.fields.updating(key,.string(XeroNativePeriod.day($0)))) })
    }

    private var controls: some View {
        VStack(alignment:.leading,spacing:10) {
            if !access.allowed.isDisjoint(with:["invoices","payables","profit"]) {
                Text(L10n.text("Inclusive dates (UTC)", language: language)).desktopUIFont(.headline)
                VStack(alignment:.leading) {
                    DatePicker(L10n.text("From", id: "xero.period.from", language: language),selection:date("from"),displayedComponents:.date)
                    DatePicker(L10n.text("Through", id: "xero.period.through", language: language),selection:date("to"),displayedComponents:.date)
                }
                .environment(\.timeZone,.gmt)
                .environment(\.locale, L10n.locale)
                Button(L10n.text("This month", language: language)) { replace(XeroNativePeriod.month(form.fields)) }
                if !periodValid {
                    Text(L10n.text("Choose up to 366 days in order.", language: language))
                        .foregroundStyle(DesktopWarning())
                }
            }
            if access.allowed.contains("invoices") {
                Picker(L10n.text("Due dates", language: language),selection:selection("side")) {
                    Text(L10n.text("Payable", language: language)).tag("payable")
                    Text(L10n.text("Receivable", language: language)).tag("receivable")
                }.pickerStyle(.segmented)
                Button(L10n.text("View invoices", language: language)) { perform(.read("invoices")) }.disabled(!periodValid)
            }
            if access.allowed.contains("payables") {
                Button(L10n.text("Top three outstanding bills per currency", language: language)) {
                    perform(.read("payables"))
                }.disabled(!periodValid)
                Text(L10n.text("Move the start date back to include earlier overdue bills.", language: language)).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            if access.allowed.contains("week") {
                Button(L10n.text("Bills due this week (Mon–Sun UTC)", language: language)) { perform(.read("week")) }
            }
            if access.allowed.contains("profit") {
                DesktopPicker(L10n.text("Accounting basis", language: language), selection: selection("basis"), options: [
                    .init("accrual", L10n.text("Accrual", language: language)),
                    .init("cash", L10n.text("Cash", language: language))
                ])
                Button(L10n.text("Profit and loss", language: language)) { perform(.read("profit")) }.disabled(!periodValid)
            } else {
                Text(L10n.text("Profit and loss requires separate report access in Xero and Area settings.", language: language))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        }
    }

    private func selectWeek(_ result: XeroNativeResult) {
        guard current, result.operation == "week", result.value == form.result,
              result.fields == form.fields, XeroNativePeriod.valid(result.value) else { return }
        replace(form.fields.updating("from",result.value["from"]).updating("to",result.value["to"])
            .updating("side",.string("payable")))
    }

    private func organisations(_ result: XeroNativeResult) -> some View {
        ForEach(result.rows,id:\.fieldID) { row in
            VStack(alignment:.leading,spacing:5) {
                Text(verbatim:row.fieldName).desktopUIFont(.headline)
                if result.rows.contains(where: { $0.fieldID != row.fieldID && $0.fieldName == row.fieldName }) {
                    Text(verbatim:row.fieldID).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                } else {
                    DisclosureGroup(L10n.text("Organisation ID", language: language)) {
                        Text(verbatim:row.fieldID).desktopUIFont(.caption).textSelection(.enabled)
                    }
                }
                if access.tenants.contains(row.fieldID) {
                    Button(L10n.text("Choose organisation", language: language)) {
                        guard current, result.value == form.result else { return }
                        selectedOrganisation = row
                        selection("resource").wrappedValue = row.fieldID
                    }
                }
                if result.status == "ok", client.chatProject == nil && client.project == nil {
                    Button(L10n.text("Review access", id: "xero.organisation.reviewAccess", language: language)) {
                        guard current, result.value == form.result else { return }
                        editing = XeroOrganisationReview(client:client,binding:binding,form:form,row:row)
                        reviewUnavailable = editing == nil
                    }
                }
            }
        }
    }
}

/// Offer the selected ID to the standard editor only. None of the user's
/// previously disabled actions are re-enabled when a new organisation is added.
@MainActor
private struct XeroOrganisationReview: Identifiable {
    let id = UUID()
    let session: ComponentBindingSession
    let draft: BindingDraft

    init?(client: ComponentClient, binding: ComponentJSON, form: ComponentActionForm, row: ComponentJSON) {
        guard let result = XeroNativeResult(form), result.operation == "organisations",
              result.status == "ok", result.rows.contains(row), let revision = client.revision,
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              connector.text("entry") == "xero", connector.items("projects").isEmpty,
              let item = client.installations.first(where: { $0["id"] == binding["installation"] }),
              let entry = item["manifest"]?.items("connectors").first(where: { $0.fieldID == "xero" }),
              let session = ComponentBindingSession(client:client,revision:revision,item:item,entry:entry,
                                                   kind:"connector",existing:connector) else { return nil }
        self.session = session
        var updated = session.draft
        let ids = connector.strings("resources")
        if !ids.contains(row.fieldID) {
            updated.value = updated.value.updating("resources",.array((ids + [row.fieldID]).map(ComponentJSON.string)))
                .updating("eligible",.bool(false))
        }
        draft = updated
    }
}
