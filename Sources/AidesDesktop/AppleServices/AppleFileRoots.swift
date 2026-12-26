import AidesCore
import AppKit
import SwiftUI

/// A short-lived URL, available only while the matching lease is running.
struct AppleFileRoot: Sendable {
    let chain: AppleFileChain
    let grant: AppleFileGrant
    let location: AppleFileLocation
    let validate: @Sendable (AppleFileChain) async throws -> Void

    var url: URL { chain.url }
    var kind: AppleFileRootKind { chain.item.kind }

    func check() async throws { try await validate(chain) }

    func item(_ next: AppleFileChain) throws -> AppleFileRoot {
        guard chain.root == next.root, chain.identity == next.identity, next.children.starts(with: chain.children)
        else { throw AppleFailure.unauthorized }
        return .init(chain: next, grant: grant, location: location, validate: validate)
    }
}

struct AppleFileChoice: Sendable {
    let url: URL
    let syncFolder: Bool
}

@MainActor
final class AppleFileRoots {
    typealias Picker = @MainActor (AppleSourceRequest) async throws -> AppleFileChoice
    typealias Refresh = @MainActor () async throws -> AppleFileGrantList
    private let vault: AppleFileVault
    private let picker: Picker
    private var device: AppleFileDevice?
    private var protected: () -> [String]? = { nil }
    private var epoch = UUID()
    private var chooser: UUID?
    private var cleanup: Task<Void, Never>?
    // Retain identities only. A fresh bookmark resolution supplies the scoped
    // URL for each lease, including a subsequent request for an existing item.
    private var items: [UUID: (grant: AppleFileGrant, children: [AppleFileIdentity], expires: Date)] = [:]

    static let didRevoke = Notification.Name("AidesAppleFileGrantRevoked")
    static let shared: AppleFileRoots = {
        let keys = LocalKeychain(service: "org.typogalaxy.aides.apple-file-roots")
        let vault = AppleFileVault(read: { try keys.read(account: $0) },
                                   save: { try keys.save($0, account: $1) },
                                   remove: { try keys.delete(account: $0) })
        return AppleFileRoots(vault: vault, picker: AppleFilePicker.choose)
    }()

    init(vault: AppleFileVault, picker: @escaping Picker) {
        self.vault = vault
        self.picker = picker
    }

    func start(workspace: UUID, device: UUID, protected: @escaping () -> [String]?, refresh: Refresh? = nil) {
        stop()
        self.device = AppleFileDevice(workspace: workspace, target: device)
        self.protected = protected
        guard let refresh else { return }
        let session = epoch
        cleanup = Task { [weak self] in
            while !Task.isCancelled {
                guard self?.epoch == session else { return }
                await self?.reconcile(refresh)
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    func clearHandles() { items.removeAll() }

    func stop() {
        cleanup?.cancel()
        cleanup = nil
        chooser = nil
        epoch = UUID()
        device = nil
        protected = { nil }
        items.removeAll()
    }

    func reconcile(_ refresh: Refresh) async {
        guard let device else { return }
        let session = epoch
        items = items.filter { $0.value.expires > .now }
        do {
            let snapshot = try await vault.index(device)
            guard session == epoch, !Task.isCancelled, !snapshot.isEmpty else { return }
            let response = try await refresh()
            guard session == epoch, !Task.isCancelled else { return }
            try await vault.reconcile(response, device: device, snapshot: snapshot)
            let live = Set(try await vault.index(device).map(\.grant))
            guard session == epoch else { return }
            items = items.filter { live.contains($0.value.grant) }
            for entry in snapshot where !live.contains(entry.grant) {
                NotificationCenter.default.post(name: Self.didRevoke, object: entry.grant.resource)
            }
        } catch {
            // A network error or an incomplete response is never evidence of
            // revocation. Every operation still requires a fresh online lease.
        }
    }

    /// A protected-path snapshot never suffices on its own. Recheck the
    /// desktop session every time a bookmark is opened and before each write.
    func iWorkAccess(_ call: AppleInvocation) throws -> IWorkAccess {
        guard ["apple.pages", "apple.numbers", "apple.keynote"].contains(call.profile) else { throw AppleFailure.revoked }
        return try scopedAccess(call)
    }

    func photosAccess(_ call: AppleInvocation) throws -> IWorkAccess {
        guard call.profile == "apple.photos" else { throw AppleFailure.revoked }
        return try scopedAccess(call)
    }

    private func scopedAccess(_ call: AppleInvocation) throws -> IWorkAccess {
        let session = epoch
        return try IWorkAccess(vault: vault) { [weak self] in
            guard let self, session == epoch, let device,
                  device.target == call.target, device.workspace == call.workspace,
                  call.profile != "apple.files", AppleFileVault.profiles.contains(call.profile),
                  let paths = protected() else { throw AppleFailure.revoked }
            return paths
        }
    }

    private func scope(_ call: AppleInvocation, session: UUID) throws -> [String] {
        guard session == epoch, let device, device.target == call.target, device.workspace == call.workspace,
              call.profile == "apple.files", let paths = protected() else { throw AppleFailure.revoked }
        return paths
    }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        guard chooser == nil else { throw AppleFailure.busy }
        let call = request.invocation
        guard call.authorization, !call.mutation, call.operation == "selectSource", call.resource.isEmpty,
              !request.actions.isEmpty else { throw AppleFailure.invalid }
        let session = epoch
        _ = try scope(call, session: session)
        chooser = call.id
        defer { if chooser == call.id { chooser = nil } }
        try await request.check()
        _ = try scope(call, session: session)
        let choice = try await picker(request)
        defer { choice.url.stopAccessingSecurityScopedResource() }
        try await request.check()
        let paths = try scope(call, session: session)
        let record: AppleFileBookmark
        do {
            record = try await Task.detached {
                try DeviceFileSnapshot.withoutHydration {
                    try AppleFileBookmark(selection: choice.url, synced: choice.syncFolder,
                                          request: request, protected: paths)
                }
            }.value
        } catch { throw AppleFailure.unauthorized }
        try await request.check()
        _ = try scope(call, session: session)
        do { try await vault.insert(record, expires: request.expires) }
        catch { throw AppleFailure.unavailable }
        do {
            try await request.check()
            _ = try scope(call, session: session)
        } catch {
            try? await vault.discard(record.grant, device: record.device)
            throw error
        }
        let source: String = switch record.location {
        case .local: L10n.lookup("File location on this Mac")
        case .mounted: L10n.lookup("Mounted volume")
        case .iCloud: "iCloud Drive"
        case .synced: L10n.lookup("Synced folder on this Mac")
        }
        return AppleSourceSelection(resourceID: record.grant.resource.uuidString,
                                    label: "\(record.identity.name) · \(source)")
    }

    func withRoot(_ request: AppleServiceRequest,
                  body: @MainActor (AppleFileRoot) async throws -> ComponentJSON) async throws -> ComponentJSON {
        let call = request.invocation
        let session = epoch
        _ = try scope(call, session: session)
        try await request.check()
        let record: AppleFileBookmark
        do { record = try await vault.load(call) }
        catch { throw AppleFailure.revoked }
        let paths = try scope(call, session: session)
        try await request.check()
        let chain: AppleFileChain
        do {
            chain = try await Task.detached {
                try DeviceFileSnapshot.withoutHydration { try record.open(protected: paths) }
            }.value
        } catch { throw AppleFailure.revoked }
        defer { chain.root.stopAccessingSecurityScopedResource() }
        let root = AppleFileRoot(chain: chain, grant: record.grant, location: record.location) { [weak self] item in
            guard let self else { throw AppleFailure.revoked }
            try await request.check()
            // Local reconciliation may have removed this bookmark while a
            // remote lease check or file coordinator was suspended. Consult
            // the grant index only. Do not reopen the keychain or the URL.
            guard let grants = try? await self.vault.index(record.device),
                  grants.contains(where: { $0.grant == record.grant }) else { throw AppleFailure.revoked }
            let paths = try await self.scope(call, session: session)
            try item.validate(protected: paths)
            try Task.checkCancellation()
        }
        try await root.check()
        let output = try await body(root)
        do { try await root.check() }
        catch { throw call.mutation ? AppleFailure.unknown : error }
        return output
    }

    /// Random handles have no meaning on another device, grant or desktop
    /// session. An expired handle can only be replaced by browsing again.
    func issue(_ item: AppleFileRoot) -> String {
        if items.count >= 4096 {
            for key in Array(items.keys.prefix(512)) { items.removeValue(forKey: key) }
        }
        let id = UUID()
        items[id] = (item.grant, item.chain.children, Date().addingTimeInterval(900))
        return id.uuidString
    }

    func resolve(_ id: String, in root: AppleFileRoot) throws -> AppleFileRoot {
        if id.isEmpty { return root }
        return try root.item(root.chain.restoring(descendants(id, grant: root.grant)))
    }

    func descendants(_ id: String, grant: AppleFileGrant) throws -> [AppleFileIdentity] {
        guard let key = UUID(uuidString: id), let token = items[key],
              token.expires > .now, token.grant == grant else { throw AppleFailure.revoked }
        return token.children
    }
}

@MainActor @Observable
final class AppleFileLocationSelection {
    var syncFolder = false
}

struct AppleFileLocationAccessory: View {
    @Bindable var selection: AppleFileLocationSelection

    var body: some View {
        DesktopPicker(L10n.lookup("File location on this Mac"), selection: $selection.syncFolder, options: [
            .init(false, L10n.lookup("This Mac, mounted volume or iCloud Drive")),
            .init(true, L10n.lookup("OneDrive, Google Drive or another synced folder on this Mac"))
        ], showsLabel: false)
        .accessibilityIdentifier("apple-file-location")
        .desktopWindowStyle(accessory: true)
    }
}

@MainActor
enum AppleFilePicker {
    static func choose(_ request: AppleSourceRequest) async throws -> AppleFileChoice {
        try await request.check()
        let actions = ["browse": "Browse this folder", "details": "File details", "read": "Read file contents",
                       "download": "Download selected files", "create": "Save new copies",
                       "reveal": "Show in Finder", "open": "Open selected files",
                       "preview": "Preview selected files", "grapher": "Open in Grapher"]
        let labels = try request.actions.map { action in
            guard let label = actions[action] else { throw AppleFailure.invalid }
            return L10n.lookup(label)
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = L10n.lookup("Choose a file location on this Mac")
        panel.message = L10n.lookup("Choose one file or folder. A folder includes its subfolders.") +
            "\n" + request.invocation.component + " · " + labels.joined(separator: ", ")
        let location = AppleFileLocationSelection()
        let accessory = NSHostingView(rootView: AppleFileLocationAccessory(selection: location))
        accessory.setFrameSize(accessory.fittingSize)
        panel.accessoryView = accessory
        panel.isAccessoryViewDisclosed = true
        let answer = await withTaskCancellationHandler {
            await panel.begin()
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
        do { try await request.check() }
        catch {
            if answer == .OK { panel.url?.stopAccessingSecurityScopedResource() }
            throw error
        }
        guard answer == .OK, panel.urls.count == 1, let url = panel.url, url.isFileURL else { throw AppleFailure.cancelled }
        return AppleFileChoice(url: url, syncFolder: location.syncFolder)
    }
}
