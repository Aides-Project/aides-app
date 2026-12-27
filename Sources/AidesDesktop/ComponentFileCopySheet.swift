import AidesCore
import AppKit
import SwiftUI

struct ComponentFileCopySheet: View {
    let item: ComponentFileCopy
    let source, receiver: String
    let server: ServerClient?
    let permissions: @MainActor () -> [String]?
    @Environment(\.dismiss) private var dismiss
    @ViewState private var destination: ComponentFileCopy.Destination?
    @ViewState private var status: String?
    @ViewState private var saving = false
    @ViewState private var finished = false
    @ViewState private var progress = 0.0
    @ViewState private var panel: NSOpenPanel?

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(L10n.text("Save a copy on this Mac")).desktopUIFont(.title3,weight:.semibold)
            if permissions() != nil {
                ScrollView {
                    VStack(alignment:.leading,spacing:10) {
                        Text(verbatim:item.name).desktopUIFont(.headline).textSelection(.enabled)
                        SettingsDetail(L10n.text("Source"), value: source)
                        SettingsDetail(ccText("File size", "文件大小"), value: Int64(item.size).formatted(.byteCount(style:.file).locale(L10n.locale)))
                        Divider()
                        SettingsDetail(L10n.text("Destination"), value: receiver)
                        if let destination {
                            Text(verbatim:destination.url.path).textSelection(.enabled)
                        }
                        if !receiverActive {
                            Text(L10n.text("Connection interrupted. Reconnect to the same workspace and retry."))
                                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        } else if !finished && !saving {
                            Button(L10n.text("Choose destination folder…")) { choose() }
                                .disabled(panel != nil)
                            Text(L10n.text("The original stays on the host. Existing files cannot be replaced."))
                                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        }
                        if saving {
                            ProgressView(value:progress).accessibilityLabel(L10n.text("Receiving file"))
                                .task { await receive() }
                        }
                        if let status { Text(verbatim:status) }
                        DisclosureGroup(ccText("Verification details", "校验详情")) {
                            SettingsDetail(ccText("File size", "文件大小"), value: "\(item.size) B")
                            SettingsDetail("SHA-256", value: item.digest)
                        }
                    }
                    .fixedSize(horizontal:false,vertical:true)
                    .frame(maxWidth:.infinity,alignment:.leading)
                }
            }
            Divider()
            SettingsActions(alignment: .trailing) {
                Button(L10n.text(finished ? "Close" : "Cancel")) {
                    saving = false
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                if !finished {
                    Button(L10n.text("Save Copy")) {
                        guard !saving, !finished, destination != nil, panel == nil, permissions() != nil else { return }
                        saving = true
                    }
                        .buttonStyle(.desktopFlatProminent)
                        .disabled(saving || destination == nil || panel != nil || permissions() == nil || !receiverActive)
                        .accessibilityIdentifier("component-save-copy")
                }
            }
        }
        .desktopUIFont(.body).padding(18).privacySensitive()
        .managementSheetSize(SourcePanel.size(width: 490, height: 420))
        .accessibilityIdentifier("component-file-copy")
        .modalBackdropDismiss(disabled: saving || panel != nil)
        .onChange(of:permissions() != nil,initial:true) { if permissions() == nil { dismiss() } }
        .onDisappear { saving = false; panel?.cancel(nil); panel = nil }
        .task {
            do { try await Task.sleep(for:.seconds(120)) } catch { return }
            if !finished { saving = false; dismiss() }
        }
    }

    private var receiverActive: Bool {
        server?.credential?.deviceID == item.device && server?.requests != nil
    }

    private func choose() {
        guard let window = NSApp.keyWindow, receiverActive, permissions() != nil, panel == nil, !saving else { return }
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.canCreateDirectories = false
        picker.resolvesAliases = false
        picker.prompt = L10n.text("Choose")
        picker.message = L10n.text("Choose a folder on this Mac for the new copy.")
        panel = picker
        picker.beginSheetModal(for:window) { result in
            guard self.panel === picker else { return }
            self.panel = nil
            guard result == .OK, receiverActive, picker.urls.count == 1, let url = picker.url, let protected = permissions() else { return }
            destination = nil
            status = nil
            do { destination = try item.choose(url,protected:protected) }
            catch ComponentFileCopy.Failure.conflict { status = L10n.text("A file with this name exists. Choose another folder.") }
            catch { status = L10n.text("Choose a different folder outside protected locations.") }
        }
    }

    private func receive() async {
        guard saving, let destination, let server else { saving = false; return }
        do {
            try await item.save(to:destination,server:server,check:{
                guard saving, let protected = permissions() else { throw CancellationError() }
                return protected
            },progress:{ done,total in
                guard saving, permissions() != nil else { throw CancellationError() }
                progress = Double(done) / Double(max(total,1))
            })
            guard saving, permissions() != nil, !Task.isCancelled else { return }
            status = L10n.text("Saved and verified on this Mac.")
        } catch ComponentFileCopy.Failure.unknown {
            status = L10n.text("Save could not be verified. Check the destination before trying again.")
        } catch {
            status = L10n.text("Copy failed. Check access and the destination, then select the file again.")
        }
        finished = true
        saving = false
    }
}
