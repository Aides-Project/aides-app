import AidesCore
import Foundation
import Observation

extension Workspace {
    /// Match the target used by component installation and Area removal.
    /// An address is not a verified device name.
    var componentHostName: String {
        if isLocalMode { return ccText("This Mac", "这台 Mac") }
        if let host = files.board.host {
            let name = deviceLabel(host, includeHost: false)
            if !name.trimmed.isEmpty && name != L10n.text("Unknown") { return name }
            return ccText("Unnamed host ", "未命名主机 ") + String(host.uuidString.prefix(8))
        }
        let unknown = ccText("Host name unverified", "主机名未核实")
        guard let currentWorkspaceID else { return unknown }
        return unknown + " (" + String(currentWorkspaceID.uuidString.prefix(8)) + ")"
    }
}

enum CenterPage: Hashable {
    case discover, all, installed, updates, sources, category(String), topic(String), search(String)

    var stable: Bool {
        switch self {
        case .discover, .all, .installed, .updates, .category: true
        default: false
        }
    }
}

enum CenterTab: Hashable { case overview, permissions, history, manage }

private struct CenterDestination: Equatable {
    var page = CenterPage.discover
    var detailID: String?
    var tab = CenterTab.overview
    var scroll: CGFloat = 0
    var focus: String?
}

@MainActor @Observable
final class CenterModel {
    let workspace: Workspace
    let client: ComponentClient
    let media: CenterMedia
    @ObservationIgnored var artworkScale = 2
    var sourceArea: UUID?
    private(set) var catalog: ComponentJSON?
    private(set) var notices: [ComponentJSON] = []
    private(set) var failure: String?
    var uninstallIssue: String?
    private(set) var loading = false
    private(set) var checking = false
    // Interrupting the first history read can trigger a full reload after a
    // manual check. A cached read can only resolve its own failure.
    private var manualCheckFailure: String?
    private var historyFailure: String?
    var checkFailure: String? {
        guard let manualCheckFailure else { return historyFailure }
        guard let historyFailure else { return manualCheckFailure }
        return manualCheckFailure + "\n" + historyFailure
    }
    private(set) var checkedAt: Date?
    private var loadID = UUID()
    @ObservationIgnored private var recovery: Task<Void, Never>?
    @ObservationIgnored private var minimumCatalog: (host: ComponentUpdateHost, workspace: String, revision: Int)?
    private var session = UUID()
    private var location = CenterDestination()
    private var previous: [CenterDestination] = []
    private var next: [CenterDestination] = []
    private(set) var lastPage = CenterPage.discover
    private(set) var navigationID = UUID()
    @ObservationIgnored var offset: CGFloat = 0
    @ObservationIgnored var focus: String?
    @ObservationIgnored var presentReview: ((OfficialInstallRequest) -> Void)?
    var draft: ((String) -> Void)?

    init(workspace: Workspace, client: ComponentClient, media: CenterMedia = CenterMedia()) {
        self.media = media
        self.workspace = workspace
        self.client = client
    }

    var locale: String { ccText("en", "zh") }
    var hostName: String { workspace.componentHostName }
    var connected: Bool {
        ComponentUpdateHost.current(workspace) != nil && !workspace.isConnectionBusy
    }
    var readOnly: Bool {
        !connected || catalog == nil || catalog?.flag("cached") == true ||
            catalog?["registryVersion"]?.intValue != 2 || !client.supportsMembership
    }
    var canDraft: Bool { draft != nil && connected }
    func sendToDraft(_ example: String) {
        guard canDraft, !example.trimmed.isEmpty else { return }
        draft?(example)
    }

    var title: String {
        if location.detailID != nil { return ccText("Component Details", "组件详情") }
        switch page {
        case .discover: return ccText("Discover", "发现")
        case .all: return ccText("All Components", "全部组件")
        case .installed: return ccText("Installed", "已安装")
        case .updates: return ccText("Available Updates", "可用更新")
        case .sources: return ccText("Workspace and Sources", "工作区与数据来源")
        case .category(let name): return ccCategory(name)
        case .topic(let id): return topics.first { $0.fieldID == id }?.text("title") ?? ccText("Collection", "专题")
        case .search: return ccText("Search Results", "搜索结果")
        }
    }

    var page: CenterPage {
        get { location.page }
        set { navigate(newValue) }
    }
    var tab: CenterTab {
        get { location.tab }
        set {
            guard location.tab != newValue else { return }
            location.tab = newValue
            location.scroll = 0
            restore()
        }
    }
    var current: CenterItem? { resolve(location.detailID) }
    private func resolve(_ key: String?) -> CenterItem? {
        guard let key else { return nil }
        return (key.hasPrefix("installed-") ? installed : entries).first { $0.id == key }
    }
    var canBack: Bool { !previous.isEmpty }
    var canForward: Bool { !next.isEmpty }
    var searchText: String {
        if case let .search(query) = page { return query }
        return ""
    }

    private var snapshot: CenterDestination {
        var value = location
        value.scroll = offset
        value.focus = focus
        return value
    }

    private func restore() {
        offset = location.scroll
        focus = location.focus
        navigationID = UUID()
        if page.stable { lastPage = page }
    }

    func start(on page: CenterPage) {
        guard page.stable else { return }
        if page == .discover { media.resumeLayout() }
        location = CenterDestination(page: page)
        restore()
    }

    private func visit(_ target: CenterDestination, replace: Bool = false) {
        if !replace {
            previous.append(snapshot)
            if previous.count > 80 { previous.removeFirst() }
        }
        next.removeAll()
        location = target
        restore()
    }

    func navigate(_ page: CenterPage) {
        if page == .discover { media.resumeLayout() }
        visit(CenterDestination(page: page), replace: location.detailID == nil && self.page == page)
    }

    func search(_ text: String) {
        let editing = !searchText.isEmpty && location.detailID == nil
        if text.isEmpty {
            if !searchText.isEmpty {
                while !searchText.isEmpty && canBack { back() }
                if !searchText.isEmpty { start(on: lastPage) }
                next.removeAll()
            }
        } else {
            visit(CenterDestination(page: .search(text)), replace: editing)
        }
    }

    func open(_ item: CenterItem, tab: CenterTab = .overview) {
        guard resolve(item.id) != nil else { return }
        visit(CenterDestination(page: page, detailID: item.id, tab: tab), replace: location.detailID == item.id)
    }

    func resume() {
        location = snapshot
        restore()
    }

    func back() {
        guard let prior = previous.popLast() else { return }
        next.append(snapshot)
        location = prior
        reconcile()
        restore()
    }

    func forward() {
        guard let later = next.popLast() else { return }
        previous.append(snapshot)
        location = later
        reconcile()
        restore()
    }

    private func reconcile() {
        // A successful inventory read can retire a specific installation.
        // Drop its detail routes only, preserving the exact list the user
        // came from, including search text, focus and scroll position.
        if client.revision != nil {
            let active = Set(client.installations.map { "installed-" + $0.fieldID })
            func removed(_ route: CenterDestination) -> Bool {
                guard let id = route.detailID, id.hasPrefix("installed-") else { return false }
                return !active.contains(id)
            }
            previous.removeAll { removed($0) }
            next.removeAll { removed($0) }
        }
        if let id = location.detailID, resolve(id) == nil {
            if let origin = previous.last, origin.page == location.page, origin.detailID == nil {
                location = previous.removeLast()
            } else if case .search = location.page {
                location = CenterDestination(page: location.page)
            } else {
                location = CenterDestination(page: id.hasPrefix("installed-") ? .installed : .all)
            }
            restore()
        }
        if case .category(let key) = page, catalog != nil, !categories.contains(key) {
            location = CenterDestination(page: .all)
        }
        if case .topic(let key) = page, !topics.contains(where: { $0.fieldID == key }) {
            location = CenterDestination()
        }
    }

    func action(_ item: CenterItem) {
        if item.installation != nil && !item.needsUpdate { open(item, tab: .manage) }
        else if item.actionable && !readOnly { review(item) }
        else { open(item) }
    }

    func review(_ item: CenterItem) {
        guard !loading, !checking, !readOnly, let catalog, let entry = item.entry,
              let fresh = resolve(item.id), fresh.entry == entry,
              fresh.installation?["generation"] == item.installation?["generation"],
              ["available","installable","repair"].contains(fresh.status),
              let target = OfficialInstallRequest.pinned(entry: entry, index: catalog, installation: fresh.installation)
        else { return }
        presentReview?(target)
    }

    func reset() {
        recovery?.cancel()
        recovery = nil
        minimumCatalog = nil
        session = UUID()
        loadID = UUID()
        previous.removeAll()
        next.removeAll()
        start(on: .discover)
        sourceArea = nil
        uninstallIssue = nil
        catalog = nil
        notices = []
        failure = nil
        manualCheckFailure = nil
        historyFailure = nil
        checkedAt = nil
        checking = false
        loading = false
        media.reset()
        client.invalidate()
    }

    func load(ifChanged: Bool = false, force: Bool = false, onCatalog: (() -> Void)? = nil) async {
        guard connected, !checking, !client.busy else { return }
        await refresh(fresh: nil, ifChanged: ifChanged && !force, force: force, onCatalog: onCatalog)
    }

    func checkUpdates() async {
        guard !checking, !loading, client.installations.contains(where: \.acceptsOfficialUpdates),
              let host = ComponentUpdateHost.current(workspace) else { return }
        let token = session
        let connection = workspace.connectionRevision
        checking = true
        var target = host
        #if DEBUG
        if workspace.isPreview, let id = UUID(uuidString: client.catalog?.text("workspaceID") ?? "") {
            target = ComponentUpdateHost(workspace: id, device: host.device, address: host.address, reset: host.reset)
        }
        #endif
        let result = await ComponentUpdateResult.fresh(target, client: client)
        guard token == session else { return }
        defer { checking = false }
        guard ComponentUpdateHost.current(workspace) == host, connection == workspace.connectionRevision,
              !Task.isCancelled else { return }
        switch result {
        case .checked(let rows):
            manualCheckFailure = nil
            await refresh(fresh: rows)
        case .unsupported: manualCheckFailure = ccText("Update the App Server to check all components.", "请更新工作区服务器以检查全部组件。")
        default: manualCheckFailure = ccText("Could not check for updates. Try again.", "无法检查更新，请重试。")
        }
    }

    private func readNotices(_ fresh: [ComponentJSON]?, token: UUID, host: ComponentUpdateHost,
                             connection: Int, epoch: UUID) async {
        func valid() -> Bool {
            token == loadID && !Task.isCancelled && host == ComponentUpdateHost.current(workspace) &&
                connection == workspace.connectionRevision && epoch == client.epoch && connected
        }
        guard valid() else { return }
        if let fresh {
            historyFailure = nil
            notices = fresh
            checkedAt = Date()
            return
        }
        do {
            let rows = try await ComponentUpdateResult.cached(client, includeManual: true)
            guard valid() else { return }
            historyFailure = nil
            notices = rows
            checkedAt = ComponentUpdateResult.checkedAt(rows)
        } catch {
            guard valid() else { return }
            notices = []
            checkedAt = nil
            historyFailure = ccText("Update history unavailable.", "无法读取更新检查记录。")
        }
    }

    private func refresh(fresh: [ComponentJSON]?, ifChanged: Bool = false,
                         force: Bool = false, onCatalog: (() -> Void)? = nil) async {
        guard connected, let host = ComponentUpdateHost.current(workspace) else { return }
        recovery?.cancel()
        recovery = nil
        let token = UUID()
        loadID = token
        loading = true
        defer { if loadID == token { loading = false } }
        let connection = workspace.connectionRevision
        func valid() -> Bool {
            token == loadID && !Task.isCancelled && host == ComponentUpdateHost.current(workspace) &&
                connection == workspace.connectionRevision && connected
        }
        let language = locale, scale = artworkScale
        async let prepared: Void = media.prepare(locale: language, scale: scale)
        await client.refresh(force: !ifChanged)
        guard valid() else { return }
        // An unchanged installation revision says nothing about the age of
        // the artwork. Reuse only a live binding, otherwise revalidate the
        // signed catalog below. Legacy hosts have no media to revalidate.
        if ifChanged, let catalog, let revision = client.revision,
           catalog["revision"]?.intValue == revision,
           catalog["workspaceID"] == client.catalog?["workspaceID"],
           catalog.text("deviceID") == host.device.uuidString, language == locale {
            let supportsMedia = catalog["centerVersion"]?.intValue == 1
            if !supportsMedia || media.isBound(to: client, catalog: catalog, locale: language) {
                loading = false
                onCatalog?()
                if supportsMedia {
                    await media.refresh()
                    if valid() { await recovery?.value }
                }
                return
            }
        }
        failure = nil
        do {
            guard client.revision != nil else { throw ServerError.invalidResponse }
            let epoch = client.epoch
            async let updates: Void = readNotices(fresh, token: token, host: host,
                                                  connection: connection, epoch: epoch)
            let index = try await client.request("index")
            guard valid() else { return }
            await prepared
            try await publish(index, host: host, epoch: epoch, language: language, scale: scale,
                              force: force, onCatalog: onCatalog, current: valid)
            if valid() { await recovery?.value }
            await updates
        } catch {
            guard valid() else { return }
            media.reset()
            catalog = nil
            failure = client.message ?? L10n.error(error.localizedDescription)
            reconcile()
        }
    }

    private func publish(_ index: ComponentJSON, host: ComponentUpdateHost, epoch: UUID, language: String,
                         scale: Int, force: Bool, onCatalog: (() -> Void)?, current: @MainActor () -> Bool) async throws {
        guard current(), epoch == client.epoch, language == locale else { return }
        let workspaceID = index.text("workspaceID")
        guard let revision = client.revision, index["revision"]?.intValue == revision,
              index["workspaceID"] == client.catalog?["workspaceID"], UUID(uuidString: workspaceID) != nil,
              index.text("deviceID") == host.device.uuidString, let number = index["catalogRevision"]?.intValue,
              index["cached"]?.boolValue != nil, let entries = index["entries"]?.arrayValue,
              Set(entries.map(\.fieldID)).count == entries.count else { throw ServerError.invalidResponse }
        func checkFloor() throws {
            if let floor = minimumCatalog, floor.host == host, floor.workspace == workspaceID,
               number < floor.revision { throw ServerError.invalidResponse }
        }
        try checkFloor()
        // Older paired hosts can still advertise a withdrawn repository. Filter
        // the offer before resolving recommendations, keeping installed rows intact.
        let offers = index.updating("entries", .array(entries.filter { !$0.isRetiredRepository }))
        await media.bind(client: client, catalog: offers, locale: language, scale: scale, force: force)
        guard current(), epoch == client.epoch, language == locale else { return }
        try checkFloor()
        media.onCatalogAdvance = { [weak self] next in
            self?.retireCatalog(host: host, workspaceID: workspaceID, epoch: epoch, revision: next)
        }
        // Publish authenticated content, the matching layout and local
        // artwork together. Neither host media nor notices gate interaction.
        catalog = offers
        loading = false
        reconcile()
        onCatalog?()
        await media.refresh()
    }

    private func retireCatalog(host: ComponentUpdateHost, workspaceID: String, epoch: UUID, revision: Int) {
        guard host == ComponentUpdateHost.current(workspace), epoch == client.epoch,
              workspaceID == client.catalog?.text("workspaceID") else { return }
        minimumCatalog = (host, workspaceID, revision)
        catalog = nil
        reconcile()
        // A pending signed read already has to clear the new floor. Never
        // follow a second advancing receipt recursively during recovery.
        guard !loading else { return }
        guard recovery == nil else {
            failure = L10n.error(ServerError.invalidResponse.localizedDescription)
            return
        }
        let token = loadID, language = locale
        loading = true
        recovery = Task { [weak self] in
            guard let self else { return }
            defer {
                if token == loadID {
                    loading = false
                    recovery = nil
                }
            }
            @MainActor func current() -> Bool {
                !Task.isCancelled && token == loadID && epoch == client.epoch && connected &&
                    host == ComponentUpdateHost.current(workspace) && language == locale
            }
            guard current() else { return }
            do {
                let index = try await client.request("index")
                try await publish(index, host: host, epoch: epoch, language: language,
                                  scale: artworkScale, force: true, onCatalog: nil, current: current)
            } catch {
                if current() { failure = client.message ?? L10n.error(error.localizedDescription) }
            }
        }
    }
}
