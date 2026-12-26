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

struct DesktopUpdateView: View {
    static let windowID = "aides-updates"
    let host: ComponentUpdateHost?
    let updates: DesktopUpdates
    var workspace: Workspace?
    let check: () -> Void
    @Environment(\.desktopPalette) private var palette
    @ViewState private var media = CenterMedia()
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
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
                        }
                    }
                } header: {
                    DesktopSectionHeader("Aides · " + L10n.text("This Mac"))
                }
                Section {
                    ComponentUpdateRows(result: updates.componentResult(for: host))
                } header: {
                    DesktopSectionHeader(L10n.text("Workspace components"))
                    if let host, host.address != ServerEndpoint.localAddress {
                        Text(verbatim: host.address).desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
                            .textCase(nil).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .formStyle(.desktopSettings)
            .textSelection(.enabled)
            Divider().overlay(palette.edge.color)
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Check Again"), action: check)
                    .disabled(updates.appStatus == .checking || updates.componentResult(for: host) == .checking)
                Button(L10n.text("Done")) { dismissWindow(id: Self.windowID) }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .environment(media)
        .task(id: updates.noticeStamp) {
            guard !Task.isCancelled else { return }
            media.reset()
            guard let workspace, let host, case .checked(let rows) = updates.componentResult(for: host),
                  !rows.isEmpty, host == ComponentUpdateHost.current(workspace) else { return }
            let client = ComponentClient(workspace: workspace, area: nil)
            guard let signed = try? await client.request("index"), host == ComponentUpdateHost.current(workspace),
                  signed.text("deviceID") == host.device.uuidString, let id = host.workspace,
                  signed.text("workspaceID") == id.uuidString else { return }
            let locale = DesktopLocalization.shared.language.resolved == .simplifiedChinese ? "zh" : "en"
            await media.load(client: client, catalog: signed, locale: locale)
        }
        .onChange(of: host) { media.reset(); updates.hostChanged(to: host) }
        .onDisappear { media.reset() }
        .frame(minWidth: 320, minHeight: 300)
    }

    private var spinner: some View { ProgressView().controlSize(.small) }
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
            if rows.isEmpty { Text(L10n.text("No official components installed.")) }
            ForEach(rows, id: \.installationKey) { row in
                HStack(spacing: 10) {
                    CenterArt(entry: media?.entry(forInstallation: row.installationKey),
                              kind: "mono", size: 18, fallback: row.componentSymbol)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.text("name").isEmpty ? row.installationKey : row.text("name"))
                            .desktopUIFont(.body)
                        ComponentUpdateLabel(notice: row)
                    }
                }
                .help(row.installationKey)
                .accessibilityElement(children: .combine)
                .accessibilityHint(row.installationKey)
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
        let label = Text(notice.updateDescription).desktopUIFont(.callout)
            .fixedSize(horizontal: false, vertical: true)
        if notice.updateNeedsAttention {
            label.foregroundStyle(DesktopWarning())
        } else if notice.text("status") == "available" {
            label.foregroundStyle(palette.link)
        } else {
            label.foregroundStyle(palette.secondary.color)
        }
    }
}
