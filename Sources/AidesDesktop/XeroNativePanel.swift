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
    private var chinese: Bool { page.copy.languages.first == "zh-Hans" }
    private func text(_ en: String, _ zh: String) -> String { chinese ? zh : en }
    private var current: Bool {
        lease.current(client,binding:binding,page:page,
            online:workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition) &&
        access == XeroNativeAccess(client,binding:binding,page:page)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(verbatim:access.accountLabel).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if access.allowed.contains("organisations") {
                Button(text("Organisations","组织列表")) { perform(.read("organisations")) }
                    .accessibilityIdentifier("xero-organisations")
            }
            if access.tenants.isEmpty {
                if access.allowed.contains("organisations") {
                    Text(text("Load organisations, then review access for the one you want to use.",
                              "载入组织后，请为要使用的组织复核访问权限。"))
                } else {
                    Text(text("Check organisation access for this account in Area Settings.",
                              "请在领域设置中核对此账户的组织访问权限。"))
                }
            } else {
                DesktopPicker(text("Organisation","组织"), selection: selection("resource"), options: [
                    DesktopOption("", text("Choose an organisation","选择组织"))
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
                        Text(text("Access has changed. Reload organisations.", "权限已变更，请重新载入组织。"))
                            .foregroundStyle(DesktopWarning())
                    }
                    organisations(result)
                }
                XeroNativeRows(result:result,chinese:chinese,allowed:access.allowed,perform:perform,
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
                Text(text("Access changed. Reload organisations.","访问权限已更改。请重新载入组织。"))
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
                Text(text("Inclusive dates (UTC)","起止日期均含当天（UTC）")).desktopUIFont(.headline)
                VStack(alignment:.leading) {
                    DatePicker(text("From","开始"),selection:date("from"),displayedComponents:.date)
                    DatePicker(text("Through","结束"),selection:date("to"),displayedComponents:.date)
                }
                .environment(\.timeZone,.gmt)
                .environment(\.locale,Locale(identifier:chinese ? "zh-Hans" : "en"))
                Button(text("This month","本月")) { replace(XeroNativePeriod.month(form.fields)) }
                if !periodValid {
                    Text(text("Choose up to 366 days in order.","请选择不超过 366 天的有效起止日期。"))
                        .foregroundStyle(DesktopWarning())
                }
            }
            if access.allowed.contains("invoices") {
                Picker(text("Due dates","到期日"),selection:selection("side")) {
                    Text(text("Payable","应付")).tag("payable")
                    Text(text("Receivable","应收")).tag("receivable")
                }.pickerStyle(.segmented)
                Button(text("View invoices","查看发票")) { perform(.read("invoices")) }.disabled(!periodValid)
            }
            if access.allowed.contains("payables") {
                Button(text("Top three outstanding bills per currency","查看各币种前三笔未清应付")) {
                    perform(.read("payables"))
                }.disabled(!periodValid)
                Text(text("Move the start date back to include earlier overdue bills.",
                          "如需纳入更早逾期的账单，请提前开始日期。")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            if access.allowed.contains("week") {
                Button(text("Bills due this week (Mon–Sun UTC)","本周到期未清应付（UTC 周一至周日）")) { perform(.read("week")) }
            }
            if access.allowed.contains("profit") {
                DesktopPicker(text("Accounting basis","会计口径"), selection: selection("basis"), options: [
                    .init("accrual", text("Accrual","权责发生制")),
                    .init("cash", text("Cash","收付实现制"))
                ])
                Button(text("Profit and loss","损益表")) { perform(.read("profit")) }.disabled(!periodValid)
            } else {
                Text(text("Profit and loss requires separate report access in Xero and Area settings.",
                          "损益表需在 Xero 和领域设置中单独允许读取报表。"))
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
                    DisclosureGroup(text("Organisation ID","组织 ID")) {
                        Text(verbatim:row.fieldID).desktopUIFont(.caption).textSelection(.enabled)
                    }
                }
                if access.tenants.contains(row.fieldID) {
                    Button(text("Choose organisation","选择此组织")) {
                        guard current, result.value == form.result else { return }
                        selectedOrganisation = row
                        selection("resource").wrappedValue = row.fieldID
                    }
                }
                if result.status == "ok", client.chatProject == nil && client.project == nil {
                    Button(text("Review access","复核访问权限")) {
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
