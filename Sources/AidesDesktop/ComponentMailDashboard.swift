import AidesCore
import SwiftUI

/// Identified by the manifest dependency and the host connector profile,
/// independent of the package name and of user-editable labels.
struct MailWidget {
    let provider: String
    let counter: MailWidgetCounter
    let definition: ComponentJSON

    init?(entry: ComponentJSON, package: ComponentJSON) {
        guard let dependency = entry.strings("requires").first, dependency.hasPrefix("connector:"),
              entry.strings("requires").count == 1 else { return nil }
        let provider = String(dependency.dropFirst("connector:".count))
        guard let definition = package["connectors"]?[provider],
              let counter = MailWidgetCounter.allCases.first(where:{
                  entry.fieldID == ($0 == .snapshot ? provider : provider + "-" + $0.rawValue)
              }) else { return nil }
        let choices = ComponentAccountDraft.declarations(definition)
        guard ComponentMailProfile.connector(entry:provider,choices:choices)?.sending == false ||
              MailOAuthProvider.connector(entry:provider,choices:choices) != nil else { return nil }
        self.provider = provider
        self.counter = counter
        self.definition = definition
    }

    func accepts(_ page: ComponentJSON) -> Bool {
        let sources = page.items("dataSources")
        return page.text("target") == provider && page.items("actions").isEmpty && sources.count == 1 &&
            sources[0].fieldID == counter.rawValue && sources[0].text("operation") == counter.rawValue &&
            sources[0]["input"] == .object([:])
    }

    @MainActor func account(for connector: ComponentJSON, client: ComponentClient) -> ComponentJSON? {
        guard client.areaEnabled, client.project == nil, connector.text("entry") == provider,
              connector.flag("enabled"), connector.items("projects").isEmpty,
              let account = client.availableAccounts.first(where: {
                  $0["id"] == connector["connection"] && $0["entry"] == connector["entry"] &&
                  $0["installation"] == connector["installation"]
              }), ComponentMailProfile.account(account)?.sending == false ||
                  MailOAuthProvider(rawValue:provider)?.matches(account) == true,
              counter.allowed(by:Set(account.strings("scopes"))) else { return nil }
        let operations = definition.items("operations")
        guard Set(connector.strings("operations")).isSuperset(of:["refresh",counter.rawValue]),
              operations.contains(where: {
                  $0.fieldID == "refresh" && MailWidgetCounter.isService($0,provider:provider,action:"refresh",caller:"automation")
              }), operations.contains(where: {
                  $0.fieldID == counter.rawValue && MailWidgetCounter.isService($0,provider:provider,action:"read",caller:"widget")
              }), client.rules.contains(where: {
                  $0["binding"] == connector["id"] && $0.text("operation") == "refresh" &&
                  $0.text("trigger") == "schedule" && $0.flag("network") && $0.flag("enabled")
              }) else { return nil }
        return account
    }
}

extension ComponentClient {
    func mailWidget(_ binding: ComponentJSON) -> MailWidget? {
        guard binding.text("kind") == "widget",
              let package = installations.first(where:{ $0["id"] == binding["installation"] }),
              let entry = package["manifest"]?.items("widgets").first(where:{ $0.fieldID == binding.text("entry") })
        else { return nil }
        return MailWidget(entry:entry,package:package)
    }

    /// The source widget is a frozen binding too. Re-check it even though
    /// the destination view independently checks its own grant on every read.
    func pageDestination(_ target: String, from original: ComponentJSON) -> String? {
        let views = pages("view")
        guard let id = ComponentPage.destination(target,from:original,in:views) else { return nil }
        guard let mail = mailWidget(original) else { return id }
        guard target == mail.provider, let current = try? visibleWidget(matching:original),
              let connector = bindings.first(where:{ $0["id"] == current["connector"] }),
              let account = mail.account(for:connector,client:self),
              let view = views.first(where:{ $0.fieldID == id }),
              let inbox = inboxAccounts(for:view).first, inbox.account == account.fieldID,
              inbox.operations.isSuperset(of:["folders","inbox"]) else { return nil }
        return id
    }

    func confirmMailDestination(_ target: String, from source: ComponentJSON) async -> Bool {
        guard let id = pageDestination(target,from:source), mailWidget(source) != nil,
              let link = bindings.first(where:{ $0["id"] == source["connector"] }) else { return false }
        let start = epoch
        await refresh(force:true)
        return !Task.isCancelled && epoch == start && bindings.contains(link) && mailWidget(source) != nil &&
            pageDestination(target,from:source) == id
    }
}

/// Render only a committed count. Empty or denied responses have no
/// numeric fallback and must never display the previous account's data.
struct MailWidgetContent: View {
    let counter: MailWidgetCounter
    let account: ComponentJSON
    let page: ComponentPage
    let response: ComponentJSON?

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Label(account.fieldName + " · " + String(account.fieldID.prefix(8)),systemImage:"person.crop.circle")
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal:false,vertical:true)
            if let response {
                let field = counter == .snapshot ? "unread" : "count"
                if ["ok","partial"].contains(response.text("status")),
                   let count = response[field]?.intValue, count >= 0,
                   !response.text("updated").isEmpty {
                    let title = page.controls.first { $0.text("type") == "stat" }?.text("title")
                    Text(title.map(page.localize) ?? counter.label).desktopUIFont(.callout)
                    Text(verbatim:String(count)).desktopUIFont(.largeTitle,weight:.semibold).monospacedDigit()
                    let stamp = page.controls.flatMap { $0.items("children") }.first { $0.strings("fields") == ["updated"] }
                    let column = PageColumn("updated",in:stamp ?? .null,page:page)
                    Text(column.label + " · " + column.display(response["updated"]))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
                    if response.flag("stale") {
                        Label(L10n.text("Snapshot may be outdated"),systemImage:"clock.badge.exclamationmark")
                            .foregroundStyle(DesktopWarning())
                    }
                    if response.text("status") == "partial" {
                        Text(L10n.text("Some results are incomplete.")).foregroundStyle(DesktopWarning())
                    }
                    let hints = page.controls.filter { $0.text("type") == "text" }
                    ForEach(hints.indices,id:\.self) { index in
                        Text(page.localize(hints[index].text("text"))).desktopUIFont(.caption)
                            .foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
                    }
                } else if response.text("status") == "empty" {
                    Text(page.emptyMessage ?? L10n.text("No results")).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal:false,vertical:true)
                } else {
                    Text(InboxAccount.notice(for:response) ?? page.errorMessage ?? L10n.text("Unavailable"))
                        .foregroundStyle(DesktopWarning()).fixedSize(horizontal:false,vertical:true)
                }
            }
        }.accessibilityElement(children:.combine)
    }
}
