import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension ShortcutInput {
    var label: String {
        switch self {
        case .none: L10n.lookup("No input")
        case .text: L10n.lookup("Text")
        case .file: L10n.lookup("Selected TXT file")
        }
    }
}

extension ShortcutOutput {
    var label: String {
        switch self {
        case .none: L10n.lookup("Discard result")
        case .text: L10n.lookup("Text")
        }
    }
}

extension ShortcutChoice {
    var label: String {
        "“\(item.name)” · \(scope.purpose) · \(scope.input.label) → \(scope.output.label)"
    }
}

/// The only screen on which the local catalog is visible. Never send the
/// collection to a component, the workspace host, or the requesting Mac.
@MainActor
final class ShortcutPanel: NSObject, ShortcutPicker, NSWindowDelegate {
    private enum Reply: Sendable { case selected(ShortcutChoice), file(ComponentFilePin) }
    private var continuation: CheckedContinuation<Reply, any Error>?
    private var window: NSWindow?
    private var deadline: Task<Void, Never>?
    private var pendingView: Task<Void, Never>?
    private var active: UUID?

    func choose(_ catalog: ShortcutCatalog, actions: Set<String>, expires: Date,
                view: @escaping ShortcutView) async throws -> ShortcutChoice {
        let reply = try await wait(expires) { id in
            let content = ShortcutSelection(catalog: catalog, actions: actions, inspect: { [weak self] item in
                guard let self, self.active == id, self.pendingView == nil else { return }
                self.pendingView = Task { [weak self] in
                    do {
                        try await view(item)
                        if self?.active == id { self?.pendingView = nil }
                    } catch { self?.finish(id, .failure(error)) }
                }
            }, finish: { [weak self] choice in
                if let choice { self?.finish(id, .success(.selected(choice))) }
                else { self?.finish(id, .failure(AppleFailure.cancelled)) }
            })
            let panel = NSPanel(contentViewController: NSHostingController(rootView: content))
            panel.styleMask = [.titled, .closable, .resizable]
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.title = L10n.lookup("Choose a shortcut")
            panel.delegate = self
            panel.center()
            self.window = panel
            NSApp.activate()
            panel.makeKeyAndOrderFront(nil)
        }
        guard case .selected(let choice) = reply else { throw AppleFailure.invalid }
        return choice
    }

    func file(for choice: ShortcutChoice, expires: Date, check: @escaping ShortcutCheck) async throws -> ComponentFilePin {
        let reply = try await wait(expires) { id in
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [UTType(filenameExtension: "txt") ?? .plainText]
            panel.allowsOtherFileTypes = false
            panel.canCreateDirectories = false
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.resolvesAliases = false
            panel.prompt = L10n.lookup("Pass copy and run")
            panel.message = choice.label + "\n" + L10n.lookup("Choose one local UTF-8 .txt file up to 128 KiB. The shortcut may send its contents outside this Mac.")
            self.window = panel
            NSApp.activate()
            panel.begin { [weak self] response in
                guard let self, self.active == id else { return }
                guard response == .OK, panel.urls.count == 1, let selected = panel.url, selected.isFileURL else {
                    self.finish(id, .failure(AppleFailure.cancelled))
                    return
                }
                do {
                    guard expires > .now else { throw AppleFailure.timeout }
                    let selection = try ShortcutFileCopy.capture(selected)
                    self.pendingView = Task {
                        do {
                            let pin = try await ShortcutFileCopy.confirm(selection, check: check)
                            self.finish(id, .success(.file(pin)))
                        } catch { self.finish(id, .failure(error)) }
                    }
                } catch { self.finish(id, .failure(error)) }
            }
        }
        guard case .file(let pin) = reply else { throw AppleFailure.invalid }
        return pin
    }

    private func wait(_ expires: Date, open: (UUID) -> Void) async throws -> Reply {
        guard active == nil else { throw AppleFailure.busy }
        guard expires > .now else { throw AppleFailure.timeout }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                self.active = id
                deadline = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow)))
                    guard !Task.isCancelled else { return }
                    self?.finish(id, .failure(AppleFailure.timeout))
                }
                open(id)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id, .failure(AppleFailure.cancelled)) }
        }
    }

    func windowWillClose(_ notification: Notification) { cancel() }

    func cancel() {
        if let active { finish(active, .failure(AppleFailure.cancelled)) }
    }

    private func finish(_ id: UUID, _ result: Result<Reply, any Error>) {
        guard active == id, let continuation else { return }
        active = nil
        self.continuation = nil
        deadline?.cancel()
        deadline = nil
        pendingView?.cancel()
        pendingView = nil
        if let picker = window as? NSOpenPanel { picker.cancel(nil) }
        window?.delegate = nil
        window?.orderOut(nil)
        window = nil
        continuation.resume(with: result)
    }
}

struct ShortcutSelection: View {
    let catalog: ShortcutCatalog
    let actions: Set<String>
    let inspect: (ShortcutIdentity) -> Void
    let finish: (ShortcutChoice?) -> Void
    @ViewState private var selection = -1
    @ViewState private var input: ShortcutInput = .none
    @ViewState private var output: ShortcutOutput = .none
    @ViewState private var purpose = ""

    private var item: ShortcutIdentity? {
        catalog.items.indices.contains(selection) ? catalog.items[selection] : nil
    }

    var body: some View {
        SourceForm(height: 520) {
            Picker(L10n.lookup("Shortcuts") + " " + catalog.version, selection: $selection) {
                Text(verbatim: L10n.lookup("Choose a shortcut…")).tag(-1)
                ForEach(catalog.items.indices, id: \.self) { index in
                    Text(verbatim: catalog.items[index].name).tag(index)
                }
            }
            .desktopSelectionControl()
            .onChange(of: selection) {
                input = .none
                output = .none
                purpose = ""
            }
            if let item {
                Text(verbatim: item.name).desktopUIFont(.body, weight: .medium)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(L10n.lookup("View in Shortcuts")) {
                if let item { inspect(item) }
            }.disabled(item == nil)
            TextField(L10n.lookup("For example, format meeting notes"), text: $purpose)
                .desktopInput(label: L10n.lookup("Purpose"))
            if !purpose.isEmpty && !ShortcutIdentity.safeLabel(purpose, limit: 64) {
                Text(verbatim: L10n.lookup("Enter a short purpose without links or extra spaces (up to 64 UTF-8 bytes)."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            if actions.contains("run") {
                Picker(L10n.lookup("Shortcut input"), selection: $input) {
                    ForEach(ShortcutInput.allCases, id: \.self) { Text(verbatim: $0.label).tag($0) }
                }
                .desktopSelectionControl()
                Picker(L10n.lookup("Output"), selection: $output) {
                    ForEach(ShortcutOutput.allCases, id: \.self) { Text(verbatim: $0.label).tag($0) }
                }
                .desktopSelectionControl()
                Text(verbatim: L10n.lookup("Connecting does not run the shortcut. Its steps can change and may send data externally or modify files. Review the steps before each run."))
                    .fixedSize(horizontal: false, vertical: true)
            }
        } actions: {
            Button(L10n.lookup("Cancel")) { finish(nil) }.keyboardShortcut(.cancelAction)
            Button(L10n.lookup("Use this shortcut")) {
                if let item {
                    finish(ShortcutChoice(item: item, scope: .init(input: input, output: output,
                                                                  purpose: purpose, actions: actions)))
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(item == nil || !ShortcutIdentity.safeLabel(purpose, limit: 64))
        }
    }
}
