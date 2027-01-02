import AidesCore
import Foundation
import Observation

/// All component data leases are scoped to one verified connection and Area.
/// The existing subscription remains the only workspace long poll.
@MainActor
@Observable
final class ComponentClient {
    typealias Payload = [String: ComponentJSON]
    let area: UUID?
    let project: UUID?
    // Explicit preferences are useful for independent offline and paired sessions.
    // Live clients read the local observable setting when rendering.
    var componentPreferences: [String]?
    var includeLegacyIcons = false
    var noticeSelection: NoticeSelection?
    // Only a chat's dedicated native panel sets this. Dashboard destinations
    // remain Area-only and project bindings never join an Area menu.
    var chatProject: UUID?

    func chatProjectContains(_ page: ComponentJSON) -> Bool {
        guard let chatProject, page.text("kind") == "view", page.text("area") == area?.uuidString else { return false }
        return page.strings("projects").contains(chatProject.uuidString)
    }

    func pageProject(_ page: ComponentJSON) -> UUID? {
        project ?? (chatProjectContains(page) ? chatProject : nil)
    }

    private func sharesProject(_ connector: ComponentJSON, with page: ComponentJSON) -> Bool {
        guard let project = pageProject(page), page.strings("projects").contains(project.uuidString) else { return false }
        let projects = Set(connector.strings("projects"))
        return projects.contains(project.uuidString) && Set(page.strings("projects")).isSubset(of:projects)
    }
    @ObservationIgnored private var layoutQueue: WidgetLayoutQueue?
    var widgetLayout: WidgetLayoutQueue {
        if let layoutQueue { return layoutQueue }
        let queue = WidgetLayoutQueue(client: self)
        layoutQueue = queue
        return queue
    }
    private(set) var catalog: ComponentJSON? {
        didSet { layoutQueue?.catalogChanged() }
    }
    private(set) var message: String?
    private(set) var busy = false
    var mastoBookmarks = [MastoTileState.Grant:MastoTileState.Event]()
    @ObservationIgnored private var reconcilesLocalDrafts = false
    private(set) var epoch = UUID() {
        didSet { mastoBookmarks.removeAll() }
    }
    let widgetValues = WidgetProjections()
    private var pendingGrants = Set<String>()
    private var refreshID = UUID()

    /// Retire changed grants immediately, before the replacement catalog
    /// travels. A data-only update keeps all unaffected widget leases alive.
    func observe(_ next: ComponentPublication?) {
        let previous = widgetValues.publication
        guard previous != next else { return }
        if let previous {
            let changed = previous.sources.keys.filter { previous.sources[$0]?.access != next?.sources[$0]?.access }
            pendingGrants.formUnion(changed)
        }
        widgetValues.publish(next)
    }

    func displayEpoch(_ page: ComponentJSON) -> UUID {
        if page.text("kind") == "widget", let id = widgetValues.access(page.fieldID) { return id }
        return epoch
    }

    func widgetValue(_ page: ComponentJSON) -> UUID {
        widgetValues.value(page.fieldID) ?? epoch
    }

    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    // A signed presentation must remain scoped to the same live connection
    // even when a management sheet outlives the workspace that opened it.
    @ObservationIgnored private(set) var mediaHost: (() -> ComponentUpdateHost?)?
    private let transport: @MainActor (Payload, Bool) async throws -> ComponentJSON

    convenience init(area: UUID?, project: UUID? = nil,
                     transport: @escaping @MainActor (Payload) async throws -> ComponentJSON) {
        self.init(area: area, project: project) { payload, _ in try await transport(payload) }
    }

    init(area: UUID?, project: UUID? = nil,
         requestTransport: @escaping @MainActor (Payload, Bool) async throws -> ComponentJSON) {
        self.area = area
        self.project = project
        self.transport = requestTransport
    }

    convenience init(workspace: Workspace, area: UUID?, project: UUID? = nil) {
        let reset = workspace.workspaceResetRevision
        self.init(area: area, project: project) { payload, waitingForApple in
            // A settings window can exist before the initial pair has finished.
            guard workspace.isConnected, let device = workspace.deviceID,
                  workspace.workspaceResetRevision == reset, workspace.connectionError == nil,
                  !workspace.hasPendingTransition else { throw CancellationError() }
            let session = try workspace.authenticated()
            let connection = workspace.connectionRevision
            @MainActor func current() -> Bool {
                guard workspace.isConnected, workspace.deviceID == device, workspace.workspaceResetRevision == reset,
                      workspace.connectionRevision == connection, workspace.connectionError == nil,
                      !workspace.hasPendingTransition, let active = try? workspace.authenticated() else { return false }
                return session.belongsToSameLease(as: active)
            }
            let result: ComponentJSON
            do {
                result = try await session.post(["components","manage"], body: payload, waitingForApple: waitingForApple)
            } catch {
                guard current() else { throw CancellationError() }
                throw error
            }
            guard current() else { throw CancellationError() }
            if let id = result["workspaceID"]?.stringValue, let expected = workspace.currentWorkspaceID,
               UUID(uuidString: id) != expected { throw CancellationError() }
            return result
        }
        reconcilesLocalDrafts = !workspace.isPreview
        mediaHost = { [weak workspace] in
            guard let workspace, workspace.workspaceResetRevision == reset else { return nil }
            return ComponentUpdateHost.current(workspace)
        }
    }

    var widgetRevision: Int? { catalog?["widgetRevision"]?.intValue }
    private(set) var reviewStamp = UUID()
    func reviewChanged() { reviewStamp = UUID() }

    var revision: Int? { catalog?["revision"]?.intValue }
    var installations: [ComponentJSON] { catalog?.items("installations") ?? [] }
    var bindings: [ComponentJSON] {
        (catalog?.items("bindings") ?? []).filter { binding in
            guard let area, binding.text("area") == area.uuidString else { return false }
            let projects = binding.strings("projects")
            return project.map { projects.isEmpty || projects.contains($0.uuidString) } ?? true
        }
    }
    var datasets: [ComponentJSON] {
        (catalog?.items("datasets") ?? []).filter { $0.text("area") == area?.uuidString }
    }
    var connections: [ComponentJSON] { catalog?.items("connections") ?? [] }
    var rules: [ComponentJSON] { catalog?.items("rules") ?? [] }
    var documents: [ComponentJSON] { catalog?.items("documents") ?? [] }

    /// Expiry needs to remove visible values even if the workspace is otherwise idle.
    /// The server independently checks its own clock at each use.
    private func watchExpiry() {
        expiryTask?.cancel()
        let earliest = bindings.filter { $0.flag("enabled") }.flatMap {
            [$0["expires"]?.intValue, accountExpiry(for:$0)].compactMap { $0 }
        }.min()
        guard let earliest else { return }
        let start = epoch
        let delay = min(86_400, Double(earliest) - Date.now.timeIntervalSince1970)
        if delay <= 0 {
            invalidate()
            message = L10n.text("Access expired. Reload the page.")
            return
        }
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.epoch == start else { return }
            if delay >= 86_400 && Date.now.timeIntervalSince1970 < Double(earliest) {
                self.watchExpiry()
                return
            }
            self.expiryTask = nil
            self.invalidate()
            await self.refresh(force: true)
        }
    }

    func invalidate() {
        widgetValues.publish(nil)
        pendingGrants.removeAll()
        noticeSelection = nil
        expiryTask?.cancel()
        expiryTask = nil
        epoch = UUID()
        refreshID = UUID()
        catalog = nil
        message = nil
    }

    func refresh(force: Bool = false, languagesOnly: Bool = false, refreshRuns: Bool = false,
                 publication: ComponentPublication? = nil) async {
        let id = UUID()
        refreshID = id
        do {
            if let publication {
                guard publication == widgetValues.publication else { return }
                if revision == publication.revision, widgetRevision == publication.widgetRevision,
                   pendingGrants.isEmpty { return }
            } else if !force, let revision {
                let stamp = try await request("revision")
                guard id == refreshID else { return }
                if stamp["revision"]?.intValue != revision {
                    // Do not display any pre-revocation data while the new catalog travels.
                    catalog = nil
                    epoch = UUID()
                } else if !refreshRuns, stamp["widgetRevision"]?.intValue == widgetRevision {
                    // Queue and dispatch only change the workspace revision.
                    // The rules page reads through on those subscription events.
                    return
                }
            }
            var payload: Payload = ["localeCapability":.number(Double(NativePresentation.localizedVersion))]
            if languagesOnly { payload["languagesOnly"] = .bool(true) }
            else if includeLegacyIcons { payload["includeIcons"] = .bool(true) }
            let cached = installations.filter { $0["locales"] != nil && !$0.text("localeStamp").isEmpty }
            if !cached.isEmpty {
                var stamps = Payload()
                for item in cached { stamps[item.fieldID] = item["localeStamp"] }
                payload["knownLocales"] = .object(stamps)
            }
            if let area { payload["area"] = .string(area.uuidString) }
            if let project { payload["project"] = .string(project.uuidString) }
            let next = try await request("catalog", payload)
            guard id == refreshID else { return }
            guard let nextRevision = next["revision"]?.intValue, next["installations"]?.arrayValue != nil else {
                throw ServerError.invalidResponse
            }
            let sameWorkspace = catalog?["workspaceID"] == next["workspaceID"]
            if revision != nextRevision || !sameWorkspace ||
                catalog?["componentsAlwaysOn"] != next["componentsAlwaysOn"] ||
                catalog?["areaEnabled"] != next["areaEnabled"] || catalog?["componentPause"] != next["componentPause"] {
                epoch = UUID()
            }
            let packages = next.items("installations").map { item in
                guard sameWorkspace, !item.flag("invalid"), item["locales"] == nil, let stamp = item["localeStamp"],
                      let old = cached.first(where: { $0.fieldID == item.fieldID && $0["localeStamp"] == stamp &&
                        $0["generation"] == item["generation"] && $0["digest"] == item["digest"] }) else { return item }
                return item.updating("locales", old["locales"])
            }
            pendingGrants.removeAll()
            catalog = next.updating("installations",.array(packages))
            pruneWidgetReports()
            pruneMastoBookmarks()
            if reconcilesLocalDrafts && !languagesOnly && project == nil && area != nil {
                MastoDrafts.shared.reconcile(client: self)
            }
            message = nil
            watchExpiry()
        } catch {
            guard id == refreshID, !Task.isCancelled else { return }
            invalidate()
            // Losing the active session cancels the transport even when this
            // view is still visible. Never expose Swift's cancellation text.
            message = error is CancellationError
                ? L10n.text("Reconnect in Settings → Server to manage components.")
                : L10n.error(error.localizedDescription)
        }
    }

    func request(_ action: String, _ fields: Payload = [:], waitingForApple: Bool = false,
                 widget: String? = nil) async throws -> ComponentJSON {
        // Even a stale editor or replayed command must not write either
        // retired switch to a host which still accepts it.
        guard action != "areaEnabled", action != "componentEnabled" else {
            throw ServerError.response(status: 409, message: Self.hostUpdateHint)
        }
        // Old paired hosts can still accept a stale setup or installation.
        // Do not fence page use, receipt recovery, removal, or uninstall.
        if ["install", "join", "activationPreview", "activate", "bind", "policy"].contains(action) {
            let target = action == "bind" ? fields["binding"]?["installation"] : fields["installation"]
            if action == "install", let entry = fields["catalogEntry"], entry.isRetiredRepository {
                throw ServerError.response(status: 409, message: entry.retirementNotice)
            }
            if let target, let package = installations.first(where: { $0["id"] == target && $0.isRetiredInstallation }),
               !(action == "bind" && fields["binding"]?["id"] != nil && fields["binding"]?["enabled"] == .bool(false)) {
                throw ServerError.response(status: 409, message: package.retirementNotice)
            }
        }
        func sourceEpoch() -> UUID { widget.flatMap { widgetValues.value($0) } ?? epoch }
        let start = sourceEpoch()
        try Task.checkCancellation()
        var payload = fields
        payload["action"] = .string(action)
        let activation = ["activationPreview", "activate", "activationReceipt"].contains(action)
        if activation {
            payload["presentationVersions"] = .array(NativePresentation.supported.map { .number(Double($0)) })
        }
        if activation || ["catalog","index","bind","page","invoke","approve","automate","connect","rotateAccount","probeAccount","oauthBegin","githubRepositories"].contains(action)
            || (action == "install" && payload["delivery"] == .string("registry")) {
            payload["hostCapabilities"] = HostCapability.advertisement
        }
        let value = try await transport(payload, waitingForApple)
        try Task.checkCancellation()
        guard start == sourceEpoch() else { throw CancellationError() }
        return value
    }

    @discardableResult
    func change(_ action: String, _ fields: Payload, at expected: Int) async throws -> ComponentJSON {
        guard !busy, revision == expected else { throw ServerError.response(status: 409, message: "Reload before saving.") }
        busy = true
        defer { busy = false }
        var payload = fields
        payload["revision"] = .number(Double(expected))
        let start = epoch
        refreshID = UUID()
        do {
            let result = try await request(action, payload)
            await refresh(force: true)
            return result
        } catch {
            // A lost reply may follow a committed edit. Reconcile once while
            // still busy, without retrying a mutation or following a new lease.
            if epoch == start, !Task.isCancelled, !(error is CancellationError) {
                if action == "activate", let receipt = try? await request("activationReceipt", payload) {
                    await refresh(force: true)
                    return receipt
                }
                if action == "widgetLayout", payload["layoutVersion"] == .number(3),
                   let requestID = payload["requestID"], let area = payload["area"],
                   let workspace = payload["workspaceID"],
                   let receipt = try? await request("widgetLayoutReceipt", [
                       "requestID": requestID, "area": area, "workspaceID": workspace
                   ]) {
                    await refresh(force: true)
                    return receipt
                }
                if epoch == start, !Task.isCancelled { await refresh(force: true) }
            }
            throw error
        }
    }

    func signInToNextcloud(_ fields: Payload, session: ComponentOAuthSession, open: (URL) -> Bool,
                           interval: Duration = .seconds(1)) async throws -> UUID {
        guard !busy, let expected = revision, fields["revision"]?.intValue == expected,
              let workspace = catalog?["workspaceID"], fields["workspaceID"] == workspace,
              let entry = fields["entry"]?.stringValue, let source = ComponentServiceSource.source(entry),
              source.requiresNextcloudLogin, installations.contains(where: {
                  $0["id"] == fields["installation"] && $0["manifest"]?.fieldID == source.component && $0.canJoinArea
              }), fields["confirmed"] == .bool(true), fields["secret"] == nil
        else { throw NextcloudSignIn.Failure.invalid }
        busy = true
        defer { busy = false }
        let id: UUID
        do {
            id = try await NextcloudSignIn.authorize(fields, client: self, session: session, open: open, interval: interval)
        } catch {
            // A dropped final reply may follow a committed connection. Never
            // issue a second login or switch workspaces to reconcile it.
            if session.current(), !Task.isCancelled { await refresh(force: true) }
            throw error
        }
        try session.check()
        await refresh(force: true)
        try session.check()
        try Task.checkCancellation()
        guard catalog?["workspaceID"] == workspace, let current = revision, current > expected,
              connections.contains(where: {
                  $0.fieldID == id.uuidString && $0["installation"] == fields["installation"] &&
                  $0.text("entry") == entry && $0.text("declaration") == entry &&
                  $0.text("origin") == source.origin && $0.text("method") == source.method &&
                  Set($0.strings("scopes")) == Set(fields["scopes"]?.arrayValue?.compactMap(\.stringValue) ?? [])
              }) else { throw NextcloudSignIn.Failure.uncertain }
        return id
    }

    @discardableResult
    func signInToGitHub(_ request: GitHubSignIn.Request, at expected: Int, session: ComponentOAuthSession,
                        present: (GitHubSignIn.Challenge?) -> Void) async throws -> UUID {
        guard !busy else { throw ServerError.invalidResponse }
        busy = true
        defer { busy = false }
        let connection = try await GitHubSignIn.authorize(request,client:self,session:session,revision:expected,present:present)
        try session.check()
        await refresh(force:true)
        try Task.checkCancellation()
        try session.check()
        return connection
    }

    /// The host holds the verifier and credentials. A new host sends the
    /// browser to the initiating Mac, which returns the callback exactly once.
    func signIn(_ fields: Payload, at expected: Int, profile: ComponentJSON? = nil,
                session: ComponentOAuthSession? = nil, presentation: AppLinkBrowser.Presentation? = nil,
                exchanging: () -> Void = {},
                connected: (UUID) -> Void = { _ in }, open: (URL) -> Bool) async throws -> Bool {
        guard !busy, revision == expected, let workspace = catalog?["workspaceID"],
              fields["workspaceID"] == workspace, fields["method"] == .string("oauth"),
              fields["secret"] == nil, fields["port"] == nil, fields["response"] == nil,
              fields["appLink"] == nil, fields["deviceFlow"] == nil, profile?.flag("deviceFlow") != true
        else { throw ServerError.invalidResponse }
        if let profile {
            guard profile["origin"] == fields["origin"], profile["declaration"] == fields["declaration"],
                  profile["origin"] != nil, profile["declaration"] != nil else { throw ServerError.invalidResponse }
        }
        let mastodonEndpoint: String?
        if fields["entry"] == .string("mastodon") || profile?.fieldID == "mastodon" ||
            fields["origin"] == .string(MastodonSignIn.origin) {
            guard fields["entry"] == .string("mastodon"), fields["subject"] == .string("oauth"),
                  fields["privateNetwork"] == .bool(false), let profile, MastodonSignIn.template(profile),
                  let consent = ReviewedAccountConsent(profile), let scopes = ReviewedAccountConsent.scopes(fields["scopes"]),
                  scopes.contains("profile"), !scopes.contains("save") || scopes.contains("timeline"),
                  Set(scopes).isSubset(of:consent.map.keys), let instance = fields["endpoint"]?.stringValue,
                  MastodonSignIn.accepts(instance) else { throw ComponentAccountAccess.Failure.invalidService }
            mastodonEndpoint = instance
        } else { mastodonEndpoint = nil }
        busy = true
        defer { busy = false }
        let kind = try OAuthLoopbackReceiver.Kind.service(profile,entry:fields["entry"]?.stringValue)
        let appLink = profile?.flag("appLink") == true
        if appLink {
            guard session != nil, fields["subject"] == .string("oauth") else {
                throw ComponentAccountAccess.Failure.invalidService
            }
        }
        let listener: OAuthLoopbackReceiver?
        if let kind { listener = try await OAuthLoopbackReceiver(kind,timeout:.seconds(300)) }
        else { listener = nil }
        defer { listener?.close() }
        var input = fields
        input["revision"] = .number(Double(expected))
        if let profile, profile.flag("standard") {
            input["profileEpoch"] = profile["profileEpoch"]
            input["semanticDigest"] = profile["semanticDigest"]
        }
        if appLink { input["appLink"] = .bool(true) }
        if let listener { input["port"] = .number(Double(listener.port)) }
        try Task.checkCancellation()
        // Keep the receipt of an in-flight begin even if the sheet is dismissed,
        // so that we can cancel the new flow without opening the browser.
        let response = try await withTaskCancellationHandler {
            try await Task {
                if let session {
                    try session.check()
                    return try await session.begin(input)
                }
                return try await request("oauthBegin",input)
            }.value
        } onCancel: { listener?.close() }
        guard let flow = response["flow"], UUID(uuidString:flow.stringValue ?? "") != nil else {
            if mastodonEndpoint != nil, let reason = MastodonSignIn.Failure(rawValue: response.text("mastodonError")) {
                throw reason
            }
            throw ServerError.invalidResponse
        }
        let lookup: Payload = ["workspaceID":workspace,"flow":flow]
        do {
            try Task.checkCancellation()
            try session?.check()
            let url = try ComponentAccountAccess.verifiedAuthorization(response,profile:profile,selected:fields["scopes"],
                                                                       mastodonEndpoint:mastodonEndpoint)
            if let profile, fields["entry"] == .string("onedrive"),
               !OneDriveConsent.verifies(url,profile:profile,response:response,fields:.object(fields)) {
                throw ComponentAccountAccess.Failure.invalidService
            }
            if let profile, let mail = MailConsent(rawValue:fields["entry"]?.stringValue ?? ""),
               !mail.verifies(url,profile:profile,response:response,fields:.object(fields)) {
                throw ComponentAccountAccess.Failure.invalidService
            }
            try CloudflareConnection.verify(url:url,profile:profile,response:response,fields:fields)
            try listener?.arm(authorizationURL:url,callbackPath:profile?.text("callbackPath"),
                              issuer:profile?["issuer"]?.stringValue,
                              reviewedMCP:profile?.flag("mcp") == true ? profile?.text("resource") : nil)
            let deadline = ContinuousClock.now + .seconds(300)
            var status: ComponentJSON?
            let target: String?
            if appLink, profile?.fieldID == "xero" {
                let signIn = try XeroSignIn(url: url, selected: fields["scopes"])
                target = try await waitForResponse(lookup:lookup,session:session) { try await signIn.receive(from: presentation) }
            } else if appLink {
                let signIn = try TraktSignIn(url:url)
                target = try await waitForResponse(lookup:lookup,session:session) { try await signIn.receive(from: presentation) }
            } else {
                guard open(url) else { throw ComponentAccountAccess.Failure.browser }
                if let listener {
                    target = try await waitForResponse(lookup:lookup,session:session) { try await listener.receive().rawTarget }
                    listener.close()
                } else { target = nil }
            }
            if let target {
                try Task.checkCancellation()
                try session?.check()
                exchanging()
                var submission = lookup
                submission["response"] = .string(target)
                do {
                    status = try await request("oauthPoll",submission)
                } catch ServerError.response(let code,let message) where (400...499).contains(code) {
                    throw ServerError.response(status:code,message:message)
                } catch {
                    // A lost response can follow a successful exchange. Query
                    // the receipt with just the flow ID. Never replay the code.
                    try Task.checkCancellation()
                    try session?.check()
                    do { status = try await request("oauthPoll",lookup) }
                    catch { throw ComponentAccountAccess.Failure.unknownResult }
                }
            }
            while ContinuousClock.now < deadline {
                try session?.check()
                if status == nil { status = try await request("oauthPoll",lookup) }
                if status?.flag("identityMismatch") == true { throw ComponentSignInIdentity.Mismatch() }
                if let refusal = ExternalServiceState.refusal(status,profile:profile) { throw refusal }
                if status?.flag("denied") == true { return false }
                if let connection = status?["connection"] {
                    guard let id = UUID(uuidString: connection.stringValue ?? ""), status?.flag("pending") != true,
                          fields["reauthorizeConnection"].map({ $0 == connection }) ?? true
                    else { throw ServerError.invalidResponse }
                    await refresh(force:true)
                    try Task.checkCancellation()
                    try session?.check()
                    connected(id)
                    return true
                }
                guard status?.flag("pending") == true else { throw ServerError.invalidResponse }
                status = nil
                try await Task.sleep(for:.seconds(1))
            }
            throw ComponentAccountAccess.Failure.expired
        } catch {
            listener?.close()
            await Task {
                if let session { await session.cancel(flow) }
                else { _ = try? await request("oauthCancel",lookup) }
            }.value
            throw error
        }
    }

    /// While the browser is open the workspace can withdraw the grant, revoke
    /// the device, change providers or restart. Stop listening in each case.
    private func waitForResponse(lookup: Payload, session: ComponentOAuthSession?,
                                 receive: @escaping @Sendable () async throws -> String) async throws -> String {
        try await withThrowingTaskGroup(of:String.self) { group in
            group.addTask(operation:receive)
            group.addTask { [self] in
                while true {
                    try await Task.sleep(for:.seconds(1))
                    try await session?.check()
                    let result = try await request("oauthPoll",lookup)
                    guard result.flag("pending") else { throw ComponentAccountAccess.Failure.expired }
                }
            }
            defer { group.cancelAll() }
            guard let target = try await group.next() else { throw CancellationError() }
            return target
        }
    }

    /// A failed HTTP response after a write says nothing about delivery.
    /// Read the host's receipt, never replay the approval or invocation.
    func confirmedStatus(of approval: ComponentJSON, for page: ComponentJSON) async -> String? {
        guard let area, let workspace = catalog?["workspaceID"]?.stringValue,
              UUID(uuidString: workspace) != nil, UUID(uuidString: approval.stringValue ?? "") != nil,
              UUID(uuidString: page.fieldID) != nil, let version = page["version"], (version.intValue ?? 0) > 0,
              bindings.contains(page) else { return nil }
        let scope = pageProject(page)
        var fields: Payload = ["area": .string(area.uuidString), "workspaceID": .string(workspace),
                               "binding": .string(page.fieldID), "version": version, "approval": approval]
        fields["project"] = scope.map { .string($0.uuidString) }
        guard let receipt = try? await request("pageStatus", fields),
              catalog?["workspaceID"] == .string(workspace), pageProject(page) == scope, bindings.contains(page),
              let status = receipt["status"]?.stringValue,
              ["ok", "denied", "failed", "cancelled"].contains(status) else { return nil }
        return status
    }

    func usesCellMetric(_ page: ComponentJSON) -> Bool {
        guard page.text("kind") == "widget",
              let connector = bindings.first(where: { $0["id"] == page["connector"] }),
              let package = installations.first(where: { $0["id"] == page["installation"] })
        else { return false }
        return ComponentCellMetric.resource(in: package["connectors"]?[connector.text("entry")]) != nil
    }

    /// Keep the original widget grant while layout edits keep the page alive.
    /// Only presentation may drift. Never follow a replacement grant or a hidden card.
    func visibleWidget(matching original: ComponentJSON) throws -> ComponentJSON {
        guard !pendingGrants.contains(original.fieldID),
              mediaHost == nil || catalog?["widgetGrid"]?["version"] == .number(3) else { throw CancellationError() }
        let matches = bindings.filter { $0.fieldID == original.fieldID }
        guard matches.count == 1, let current = matches.first, current.flag("enabled"),
              current.items("projects").isEmpty, current["widgetLayout"]?.flag("hidden") != true,
              layoutQueue?.isVisible(bindingID: current.fieldID) != false,
              current.updating("widgetLayout", nil) == original.updating("widgetLayout", nil),
              !pagePresentation(current).needsReview else { throw CancellationError() }
        return current
    }

    func pageRequest(_ action: String, binding original: ComponentJSON, fields: Payload = [:]) async throws -> ComponentJSON {
        let widgetRead = original.text("kind") == "widget" &&
            (action == "page" || (action == "invoke" && fields["readOnly"] == .bool(true)))
        let binding = widgetRead ? try visibleWidget(matching: original) : original
        guard let area, binding.flag("enabled"), bindings.contains(binding),
              action == "approve" || binding["widgetLayout"]?.flag("hidden") != true,
              let version = binding["version"], let id = binding["id"] else { throw CancellationError() }
        guard !pagePresentation(binding).needsReview else { throw ComponentPagePresentation.ReviewRequired() }
        let mail = mailWidget(binding)
        if let mail {
            guard widgetRead, action == "page" || (fields["operation"] == .string(mail.counter.rawValue)
                && fields["source"] == fields["operation"] && fields["input"] == .object([:]))
            else { throw ComponentPage.Invalid.unsupported }
        }
        var body = fields
        body["binding"] = id
        body["version"] = version
        body["area"] = .string(area.uuidString)
        // Approval reuses the original request, including its time zone and locale.
        if action == "invoke" {
            body["timeZone"] = .string(TimeZone.current.identifier)
            body["locale"] = .string(Locale.current.identifier(.bcp47))
        }
        let item = installations.first { $0.fieldID == binding.text("installation") }
        let selectedProject = pageProject(binding)
        if selectedProject != nil || item?["hostRequirements"]?["apple"] != nil {
            body["workspaceID"] = catalog?["workspaceID"]
        }
        body["project"] = selectedProject.map { .string($0.uuidString) }
        if let requirements = item?["hostRequirements"] {
            guard HostCapability.accepts(requirements,advertised:HostCapability.advertisement),
                  HostCapability.accepts(requirements,advertised:catalog?["hostCapabilities"]) else {
                throw ComponentPage.Invalid.upgrade
            }
        }
        let required = item?["presentations"]?[binding.text("kind") + "." + binding.text("entry")]?.intValue
        if let required, !NativePresentation.supported.contains(required) {
            throw ComponentPage.Invalid.upgrade
        }
        body["presentationVersion"] = .number(Double(required ?? NativePresentation.version))
        // Only the selected connector can block on a target Mac. Approval
        // reuses the original operation server-side and carries only its ID.
        var waitingForApple = false
        if item?["hostRequirements"]?["apple"] != nil, let connector = binding["connector"],
           let apple = bindings.first(where: { $0["id"] == connector })?["apple"],
           let profile = apple["profile"]?.stringValue {
            if action == "invoke", let operation = body["operation"]?.stringValue,
               apple.strings("actions").contains(operation),
               let route = AppleRoute.resolve(profile: profile, operation: operation) {
                // A request for review returns immediately. Only direct reads
                // and approved operations wait for the broker.
                waitingForApple = !route.requiresApproval &&
                    (!route.effects.contains("outbound") || body["readOnly"] == .bool(true))
            } else if action == "approve", body["allow"] == .bool(true),
                      body["inspect"] == nil, body["pickup"] == nil, body["cancel"] == nil {
                waitingForApple = true
            }
        }
        let result: ComponentJSON
        if widgetRead {
            let ticket = widgetValue(binding)
            result = try await widgetValues.read(binding.fieldID, fields: body, action: action) { [body, waitingForApple] in
                try await self.request(action, body, waitingForApple: waitingForApple, widget: binding.fieldID)
            }
            try Task.checkCancellation()
            guard ticket == widgetValue(binding) else { throw CancellationError() }
        } else {
            result = try await request(action, body, waitingForApple: waitingForApple)
        }
        if body["inspect"] == nil, body["pickup"] == nil,
           action == "approve" || result.text("status") == "waiting" || result.text("status") == "unknown" {
            reviewChanged()
        }
        if widgetRead { _ = try visibleWidget(matching: original) }
        else if !bindings.contains(binding) || pagePresentation(binding).needsReview { throw CancellationError() }
        if let mail, action == "page", !mail.accepts(result["page"] ?? .null) {
            throw ComponentPage.Invalid.unsupported
        }
        return result
    }
}

struct ComponentPagePresentation {
    let label: String
    let needsReview: Bool
    var sourceSummary: String = ""

    struct ReviewRequired: LocalizedError {
        var errorDescription: String? {
            L10n.text("The connector changed. Open Area Settings → Components, check the connection, then edit and save this view or widget again.")
        }
    }
}

extension ComponentClient {
    /// Never label a frozen page with the account or dataset of a newer grant.
    func pagePresentation(_ page: ComponentJSON) -> ComponentPagePresentation {
        let package = installations.first { $0.fieldID == page.text("installation") }
        let entry = package?["manifest"]?.items(page.text("kind") + "s").first { $0.fieldID == page.text("entry") }
        func display(_ details: [String] = [], review: Bool = false) -> ComponentPagePresentation {
            let names = [entryTitle(page, localized: false)] + details + [package?.sourceLabel].compactMap { $0 }
            return ComponentPagePresentation(label: names.joined(separator: "\n"), needsReview: review,
                sourceSummary: details.joined(separator: "\n"))
        }
        if !areaEnabled || package.map(isPaused) == true ||
            (package == nil && (hasLegacyPauseProjection || componentsAlwaysOn)) {
            return display(review: true)
        }
        if let issue = accountIssue(for:page) { return display([issue.displayLabel, issue.reason], review:true) }
        guard let id = page["connector"]?.stringValue else {
            return display(review: entry?.strings("requires").contains { $0.hasPrefix("connector:") } == true)
        }
        guard let connector = bindings.first(where: { $0.fieldID == id }),
              connector.flag("enabled"), connector.text("kind") == "connector",
              connector.text("area") == page.text("area"),
              connector.items("projects").isEmpty || sharesProject(connector,with:page),
              connector["installation"] == page["installation"],
              let version = page["connectorVersion"]?.intValue, connector["version"]?.intValue == version else {
            return display(review: true)
        }
        if let package, let entry, page.text("kind") == "widget",
           let mail = MailWidget(entry:entry,package:package),
           !package.canJoinArea || !isMember(package) || mail.account(for:connector,client:self) == nil {
            return display(review:true)
        }
        var details = [String]()
        if let account = connector["connection"]?.stringValue {
            guard let connection = connections.first(where: {
                $0.fieldID == account && $0["installation"] == connector["installation"] && $0["entry"] == connector["entry"]
            }) else { return display(review: true) }
            guard accountStatus(account) == .active else { return display(review:true) }
            details.append(accountLabel(connection))
        }
        if let resource = page["configuration"]?["resource"]?.stringValue {
            guard connector.strings("resources").contains(resource) else { return display(review: true) }
            details.append(resource)
        }
        if page["configuration"]?["resource"] == nil, RSSBinding.matches(package?["connectors"]?[connector.text("entry")]),
           let source = RSSBinding.source(connector) { details.append(source) }
        if let id = connector["dataset"]?.stringValue {
            guard let dataset = datasets.first(where: { $0.fieldID == id }) else { return display(review: true) }
            let duplicate = datasets.contains { $0.fieldID != id && $0.fieldName == dataset.fieldName }
            details.append(duplicate ? "\(dataset.fieldName) (\(id.prefix(8)))" : dataset.fieldName)
        }
        let title = entryTitle(connector, localized: false)
        let duplicate = bindings.contains {
            $0.text("kind") == "connector" && $0.fieldID != id &&
                $0["installation"] == connector["installation"] && entryTitle($0, localized: false) == title
        }
        details.append(duplicate ? "\(title) (\(id.prefix(8)))" : title)
        return display(details)
    }
}

struct AreaDestination: Identifiable {
    let id: String
    let title: String
    let qualifier: String?
    let source: String
    let installation: ContextInstallation?
    let epoch: UUID

    var name: String { qualifier.map { "\(title) (\($0))" } ?? title }

    /// Resolve only against the still-visible view in this Area. A sheet
    /// rechecks the exact generation when its own directory arrives.
    @MainActor func matches(_ client: ComponentClient, in area: UUID) -> Bool {
        guard epoch == client.epoch, client.area == area, client.project == nil,
              client.revision != nil else { return false }
        let candidates = client.displayPages("view").filter { $0.fieldID == id }
        guard candidates.count == 1, let page = candidates.first else { return false }
        if let installation {
            return installation.id == page.text("installation") && installation.resolve(in: client) != nil
        }
        return true
    }
}

extension ComponentClient {
    /// Only Area-wide grants are candidates. A page bound to a Project never
    /// appears in an Area menu, even if its connector has wider authority.
    func pages(_ kind: String) -> [ComponentJSON] {
        pageList(kind, includePlaceholders:false)
    }

    /// Only the dashboard, layout editor and human navigation may include a
    /// placeholder. Widget actions, inbox groups and destinations use pages().
    func displayPages(_ kind: String) -> [ComponentJSON] {
        pageList(kind, includePlaceholders:true)
    }

    private func pageList(_ kind: String, includePlaceholders: Bool) -> [ComponentJSON] {
        bindings.filter { item in
            guard item.text("kind") == kind, item.items("projects").isEmpty else { return false }
            if item.flag("enabled"), !pagePresentation(item).needsReview { return true }
            guard includePlaceholders, item.flag("configuredEnabled"),
                  let package = installations.first(where: { $0["id"] == item["installation"] }),
                  package.canJoinArea, isMember(package), canUseComponents(for: package) else { return false }
            return accountIssue(for:item) != nil
        }.sorted { a, b in
            let left = a["widgetLayout"]?["order"]?.intValue ?? a["order"]?.intValue ?? Int.max
            let right = b["widgetLayout"]?["order"]?.intValue ?? b["order"]?.intValue ?? Int.max
            return left == right ? a.fieldID < b.fieldID : left < right
        }
    }

    func entryTitle(_ item: ComponentJSON, localized: Bool = true) -> String {
        let package = installations.first { $0.fieldID == item.text("installation") }
        let definition = package?["manifest"]?.items(item.text("kind") + "s").first { $0.fieldID == item.text("entry") }
        let name = item.text("name").trimmed
        if !name.isEmpty, name != definition?.fieldName { return name }
        if !localized { return definition?.fieldName ?? (name.isEmpty ? item.text("entry") : name) }
        let key = item.text("kind") + "." + item.text("entry")
        if let package {
            var copy = package.componentCopy
            copy.preferences = componentPreferences
            if let title = copy.message(key + ".name") { return title }
            if let record = package["pageNames"]?[key] {
                let title = record.text("title")
                if package["presentations"]?[key]?.intValue == 3 {
                    return copy.resolve(title)
                }
                var legacy = ComponentCopy.legacy(record["translations"])
                legacy.preferences = componentPreferences
                if let translated = legacy.message(title) { return translated }
            }
        }
        if ComponentCopy.prefersLegacyChinese, let translated = item["presentationTitleZH"]?.stringValue,
           !translated.isEmpty { return translated }
        return definition?.fieldName ?? (name.isEmpty ? item.text("entry") : name)
    }

    func destinations(_ kind: String = "view") -> [AreaDestination] {
        let items = displayPages(kind)
        // Widget names on old layouts belong to a placed size, not the shared source.
        let titles = items.map { entryTitle($0) }
        let counts = Dictionary(grouping: titles, by: { $0 }).mapValues(\.count)
        let qualifiers = items.enumerated().map { index, item -> String? in
            let title = titles[index]
            guard counts[title] != 1 else { return nil }
            if let issue = accountIssue(for: item) { return issue.displayLabel }
            let connector = bindings.first { $0.fieldID == item.text("connector") }
            let account = connections.first { $0.fieldID == connector?.text("connection") }
            let data = datasets.first { $0.fieldID == connector?.text("dataset") }
            let source = installations.first { $0.fieldID == item.text("installation") && $0["manifest"] != nil }
            let choices = [account.map(accountLabel), data?.fieldName, item["configuration"]?["resource"]?.stringValue,
                           connector?.fieldName, source?.componentName]
            return choices.compactMap { $0 }.first { !$0.isEmpty && $0 != title }
        }
        return items.enumerated().map { index, item in
            var qualifier = qualifiers[index]
            if counts[titles[index]] != 1 {
                let matches = items.indices.filter { titles[$0] == titles[index] && qualifiers[$0] == qualifier }
                if matches.count > 1 {
                    let short = String(item.fieldID.prefix(8))
                    let key = matches.contains { $0 != index && items[$0].fieldID.hasPrefix(short) } ? item.fieldID : short
                    qualifier = qualifier.map { "\($0) (\(key))" } ?? key
                }
            }
            let package = installations.first { $0.fieldID == item.text("installation") }
            let target = package.flatMap { isMember($0) ? ContextInstallation($0) : nil }
            return AreaDestination(id: item.fieldID, title: titles[index], qualifier: qualifier,
                                   source: pagePresentation(item).label, installation: target, epoch: epoch)
        }
    }
}
