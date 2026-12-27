import AidesCore
import Foundation
import SwiftUI

/// A short-lived display choice, never attached to the account directory.
@MainActor
struct MastodonResourceChoice {
    private let epoch: UUID
    private let revision: Int
    private let area: UUID
    private let workspace: ComponentJSON
    private let account: ComponentJSON
    private let selector: String

    func current(client: ComponentClient, selected: ComponentJSON?) -> String? {
        guard client.epoch == epoch, client.revision == revision, client.area == area, client.areaEnabled,
              client.project == nil, client.catalog?["workspaceID"] == workspace, selected == account,
              client.availableAccounts.contains(account) else { return nil }
        return selector
    }

    static func fetch(client: ComponentClient, revision: Int, service: ServiceResourceSelection,
                      account: ComponentJSON) async throws -> Self {
        let epoch = client.epoch
        guard let area = client.area, client.areaEnabled, client.project == nil,
              client.revision == revision, let workspace = client.catalog?["workspaceID"],
              service.entry == "mastodon", service.profile == service.entry, service.origin == MastodonSignIn.origin,
              client.availableAccounts.contains(account), service.accepts(account), account.strings("scopes").contains("profile")
        else { throw ServerError.invalidResponse }
        var fields: ComponentClient.Payload = [
            "workspaceID":workspace, "revision":.number(Double(revision)), "area":.string(area.uuidString),
            "connection":.string(account.fieldID), "installation":.string(service.installation)]
        let pins = fields
        fields["mastodonChoice"] = .string("display")
        let response = try await client.request("catalog",fields)
        guard response.objectValue?.count == pins.count + 1, pins.allSatisfy({ response[$0.key] == $0.value }),
              let resource = response["resource"]?.stringValue, service.validID(resource) else { throw ServerError.invalidResponse }
        let choice = Self(epoch:epoch,revision:revision,area:area,workspace:workspace,account:account,selector:resource)
        guard choice.current(client:client,selected:account) != nil else { throw CancellationError() }
        return choice
    }
}

struct MastodonResourcePicker: View {
    let client: ComponentClient
    let revision: Int
    let service: ServiceResourceSelection
    let account: ComponentJSON
    @Binding var choice: MastodonResourceChoice?
    @Binding var draft: ComponentJSON
    @ViewState private var failed = false
    @ViewState private var retry = UUID()

    private struct Request: Equatable {
        let account: ComponentJSON
        let revision: Int
        let epoch, retry: UUID
    }

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            if let resource = choice?.current(client:client,selected:account) {
                Toggle(ccText("Use this Mastodon account in this Area", "在此领域使用该 Mastodon 账户"),
                       isOn: Binding(get: { draft.strings("resources") == [resource] }, set: { enabled in
                    guard choice?.current(client:client,selected:account) == resource,
                          draft.text("connection") == account.fieldID else { return }
                    draft = draft.updating("resources",enabled ? .array([.string(resource)]) : .array([]))
                                 .updating("eligible",.bool(false))
                })).toggleStyle(.switch)
                    .accessibilityIdentifier("mastodon-confirm-resource")
                Text(verbatim: client.accountLabel(account))
                DisclosureGroup(ccText("Verified account identifier", "已核实的账号标识")) {
                    Text(verbatim:resource).desktopUIFont(.caption).textSelection(.enabled)
                        .fixedSize(horizontal:false,vertical:true)
                }
            } else if failed {
                Text(ccText("Could not verify the selected Mastodon account. Reload its permissions before saving.",
                            "无法验证所选 Mastodon 账户，请重新载入权限后再保存。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                Button(L10n.text("Retry")) { retry = UUID() }.buttonStyle(.desktopFlat)
            } else { ProgressView().controlSize(.small) }
        }
        .task(id:Request(account: account, revision: revision, epoch: client.epoch, retry: retry)) {
            choice = nil
            failed = false
            do {
                let result = try await MastodonResourceChoice.fetch(client:client,revision:revision,service:service,account:account)
                try Task.checkCancellation()
                guard draft.text("connection") == account.fieldID else { failed = true; return }
                choice = result
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}
