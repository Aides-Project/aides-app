import AidesCore
import SwiftUI

/// Both entry points open one results window, even when the main window is
/// closed, has a sheet attached, or several workspace windows are open.
struct CheckForUpdatesButton: View {
    @Environment(\.openWindow) private var openWindow
    let workspace: Workspace
    let updates: DesktopUpdates

    var body: some View {
        Button(L10n.text("Check for Updates…")) {
            openWindow(id: DesktopUpdateView.windowID)
            updates.check(workspace: workspace)
        }
    }
}

/// Keep the possible write visible before a user starts a manual scan.
struct ComponentUpdateNotice: View {
    let hostName: String

    var message: String {
        ccText("Workspace components may update automatically on \(hostName) during this check.",
               "检查时，\(hostName) 上符合策略的工作区组件可能自动更新。")
    }

    var body: some View {
        Text(verbatim: message)
            .desktopUIFont(.callout, weight: .regular)
            .foregroundStyle(DesktopSecondary())
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("component-update-install-notice")
    }
}

struct DesktopUpdateView: View {
    static let windowID = "aides-updates"
    let host: ComponentUpdateHost?
    let updates: DesktopUpdates
    var workspace: Workspace?
    let check: () -> Void

    private struct ArtworkBinding: Equatable {
        let host: ComponentUpdateHost?
        let stamp: UUID
    }

    @Environment(\.desktopPalette) private var palette
    @ViewState private var media = CenterMedia()
    @ViewState private var boundNotice: ArtworkBinding?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dismissWindow) private var dismissWindow

    private var liveHost: ComponentUpdateHost? {
        guard let workspace else { return host }
        return ComponentUpdateHost.current(workspace)
    }

    var targetSymbol: String {
        // The update session's device identifies the caller, not the installation host.
        if let workspace { return workspace.serverDeviceSymbol }
        return host?.address == ServerEndpoint.localAddress ? DeviceSymbol.current : DeviceSymbol.generic
    }

    private var targetName: String? {
        guard let host = liveHost else { return nil }
        if let workspace { return workspace.componentHostName }
        if host.address == ServerEndpoint.localAddress { return L10n.text("This Mac") }
        let fallback = ccText("Remote workspace", "远程工作区")
        return host.workspace.map { fallback + " (" + String($0.uuidString.prefix(8)) + ")" } ?? fallback
    }

    var body: some View {
        let host = liveHost
        let binding = ArtworkBinding(host: host, stamp: updates.noticeStamp)
        VStack(spacing: 0) {
            Form {
                Section {
                    SettingsActions {
                        HStack {
                            if updates.appStatus == .checking { spinner }
                            Text(updates.appStatus.message).fixedSize(horizontal: false, vertical: true)
                        }
                        if updates.canDownload {
                            Button(L10n.text("Open Download Page")) { updates.openUpdate() }
                                .buttonStyle(.desktopFlatProminent)
                        }
                    }
                } header: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        DesktopSectionHeader(ccText("Aides on this Mac", "本机 Aides"))
                        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                            Text(verbatim: version).desktopUIFont(.callout, weight: .regular, monospacedDigit: true)
                                .foregroundStyle(palette.secondary.color)
                        }
                    }
                }
                Section {
                    ComponentUpdateRows(result: updates.componentResult(for: host))
                } header: {
                    DesktopSectionHeader(L10n.text("Workspace components"))
                }
            }
            .formStyle(.desktopSettings)
            .textSelection(.enabled)
            Divider().overlay(palette.edge.color)
            VStack(alignment: .leading, spacing: 10) {
                if let targetName {
                    if host?.workspace != nil && updates.componentResult(for: host) != .unsupported {
                        ComponentUpdateNotice(hostName: targetName)
                    } else {
                        Label(targetName, systemImage: targetSymbol)
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                }
                SettingsActions(alignment: .trailing) {
                    Button(L10n.text("Check Again"), action: check)
                        .disabled(updates.appStatus == .checking || updates.componentResult(for: host) == .checking)
                    Button(L10n.text("Done")) { dismissWindow(id: Self.windowID) }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding()
        }
        .environment(boundNotice == binding ? media : nil)
        .environment(\.componentArtworkPending, boundNotice != binding)
        .task(id: binding) {
            guard !Task.isCancelled, updates.noticeStamp == binding.stamp, host == liveHost else { return }
            guard let workspace, let host, case .checked(let rows) = updates.componentResult(for: host),
                  rows.contains(where: { ComponentUpdateArtwork($0) != nil }),
                  host == ComponentUpdateHost.current(workspace) else {
                media.reset()
                boundNotice = binding
                return
            }
            let client = ComponentClient(workspace: workspace, area: nil)
            let scale = displayScale > 1 ? 2 : 1
            let locale = ccText("en", "zh")
            async let prepared: Void = media.prepare(locale: locale, scale: scale)
            let signed = try? await client.request("index")
            await prepared
            guard !Task.isCancelled, updates.noticeStamp == binding.stamp,
                  host == ComponentUpdateHost.current(workspace) else { return }
            guard let signed, signed.text("deviceID") == host.device.uuidString, let id = host.workspace,
                  signed.text("workspaceID") == id.uuidString else {
                media.reset()
                boundNotice = binding
                return
            }
            await media.bind(client: client, catalog: signed, locale: locale, scale: scale, preloadDiscovery: false)
            guard !Task.isCancelled, updates.noticeStamp == binding.stamp,
                  host == ComponentUpdateHost.current(workspace) else { return }
            boundNotice = binding
            await media.refresh()
        }
        .onChange(of: host) { boundNotice = nil; media.reset(); updates.hostChanged(to: host) }
        .onDisappear { boundNotice = nil; media.reset() }
        .frame(minWidth: 320, minHeight: 300)
    }

    private var spinner: some View { ProgressView().controlSize(.small) }
}

/// A manual result can outlive the installation it describes. Older hosts
/// omit the generation and retain the normal symbol and all status text.
struct ComponentUpdateArtwork {
    let installation, generation, version, digest: String

    init?(_ notice: ComponentJSON) {
        guard ["current", "installed"].contains(notice.text("status")),
              UUID(uuidString: notice.installationKey) != nil,
              UUID(uuidString: notice.text("generation")) != nil,
              !notice.text("version").isEmpty,
              notice.text("digest").wholeMatch(of: /[0-9a-f]{64}/) != nil else { return nil }
        installation = notice.installationKey
        generation = notice.text("generation")
        version = notice.text("version")
        digest = notice.text("digest")
    }

    @MainActor func entry(in media: CenterMedia?) -> ComponentJSON? {
        guard let entry = media?.entry(forInstallation: installation, generation: generation),
              entry.text("version") == version, entry.text("digest") == digest else { return nil }
        return entry
    }
}

struct ComponentUpdateRows: View {
    let result: ComponentUpdateResult
    @Environment(CenterMedia.self) private var media: CenterMedia?

    var body: some View {
        switch result {
        case .idle:
            Text(L10n.text("Check for Updates…"))
        case .checking:
            HStack {
                ProgressView().controlSize(.small)
                Text(L10n.text("Checking for updates…"))
            }
        case .failed:
            Text(L10n.text("Could not check for updates. Try again later.")).foregroundStyle(DesktopWarning())
        case .unsupported:
            Text(L10n.text("Update the App Server to check all installed components."))
        case .disconnected:
            Text(L10n.text("Connect to a workspace to check component updates."))
        case .changed:
            Text(L10n.text("The workspace changed. Check again for this workspace."))
        case .checked(let rows):
            if rows.isEmpty { Text(ccText("No official components eligible for updates.", "没有可检查更新的官方组件。")) }
            ForEach(rows, id: \.installationKey) { row in
                HStack(spacing: 10) {
                    CenterArt(entry: ComponentUpdateArtwork(row)?.entry(in: media),
                              kind: "mono", size: 18, fallback: row.componentSymbol)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: row.text("name").isEmpty
                             ? ccText("Installation ", "安装实例 ") + String(row.installationKey.prefix(8))
                             : row.text("name"))
                            .desktopUIFont(.body, weight: .medium).fixedSize(horizontal: false, vertical: true)
                        ComponentUpdateLabel(notice: row)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("update-" + row.installationKey)
            }
        }
    }
}

private extension ComponentJSON {
    var installationKey: String { text("installation") }
}

struct ComponentUpdateLabel: View {
    let notice: ComponentJSON
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        SettingsActions {
            Text(verbatim: notice.updateStatusTitle)
                .desktopUIFont(.callout)
                .foregroundStyle(notice.updateNeedsAttention ? palette.warning :
                                 notice.text("status") == "available" ? palette.link : palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
            if !notice.text("version").isEmpty {
                Text(verbatim: notice.text("version"))
                    .desktopUIFont(.caption, monospacedDigit: true)
                    .foregroundStyle(palette.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
