import AidesCore
import AppKit

@MainActor
final class AppleContactsAdapter: AppleServiceAdapter {
    let profile = "apple.contacts"
    private let store: any ContactsStore
    private var worker: ContactsWorker
    private let choose: (@MainActor ([String]) async throws -> Int)?
    private var sheet: NSWindow?

    init(store: any ContactsStore = SystemContactsStore(),
         choose: (@MainActor ([String]) async throws -> Int)? = nil) {
        self.store = store
        self.worker = ContactsWorker(store)
        self.choose = choose
    }

    func status() async -> AppleServiceStatus {
        let access = store.access
        if access != .authorized && access != .limited { disconnect() }
        return AppleServiceStatus(profile: profile, access: access,
                                  operations: access == .unavailable ? [] : ContactSource.operations)
    }

    func disconnect() {
        worker = ContactsWorker(store)
        closePicker()
    }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let call = request.invocation
        guard call.profile == profile, call.authorization, call.operation == "selectSource",
              call.resource.isEmpty, !call.mutation, call.caller == "view",
              call.input == .object(["actions": .array(request.actions.map(ComponentJSON.string))]),
              !request.actions.isEmpty, Set(request.actions).count == request.actions.count,
              Set(ContactSource.operations).isSuperset(of: request.actions)
        else { throw AppleFailure.invalid }
        do {
            try await request.check()
            if store.access == .notDetermined {
                try await store.requestAccess()
                try await request.check()
            }
            guard [.authorized, .limited].contains(store.access) else { throw AppleFailure.unauthorized }
            let current = worker
            let sources = try await current.sources()
            let labels = sources.enumerated().map { index, source in
                let name = source.name.components(separatedBy: .controlCharacters).joined(separator: " ")
                let kind = L10n.lookup(source.kind)
                return "\(index + 1) · \(kind)" + (name.isEmpty ? "" : " — " + String(name.prefix(48)))
            }
            try await request.check()
            guard current === worker, [.authorized, .limited].contains(store.access) else { throw AppleFailure.revoked }
            let index: Int
            if let choose { index = try await choose(labels) }
            else { index = try await pick(labels, expires: request.expires) }
            try await request.check()
            guard sources.indices.contains(index), current === worker,
                  try await current.sources().contains(sources[index]) else { throw AppleFailure.revoked }
            let source = sources[index]
            let label = labels[index]
            guard label.utf8.count <= 256 else { throw AppleFailure.tooLarge }
            return AppleSourceSelection(resourceID: source.reference(call, actions: request.actions), label: label)
        } catch { throw SystemContactsStore.failure(error) }
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        do {
            let operation = try ContactOperation(request.invocation)
            return try await worker.execute(request, operation: operation)
        } catch {
            let failure = SystemContactsStore.failure(error)
            // A revoked binding must not invalidate other areas' active references.
            if failure == .revoked && ![.authorized, .limited].contains(store.access) {
                worker = ContactsWorker(store)
            }
            throw failure
        }
    }

    private func closePicker() {
        if let sheet { sheet.sheetParent?.endSheet(sheet, returnCode: .cancel) }
    }

    private func pick(_ labels: [String], expires: Date) async throws -> Int {
        guard let window = NSApp.mainWindow ?? NSApp.keyWindow, window.isVisible else { throw AppleFailure.headless }
        guard sheet == nil, window.attachedSheet == nil else { throw AppleFailure.busy }
        let alert = NSAlert()
        alert.messageText = L10n.lookup("Choose a Contacts account")
        alert.informativeText = L10n.lookup("Only records in this account will be accessible. Linked contacts stay separate.")
        let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 28), pullsDown: false)
        menu.setAccessibilityLabel(alert.messageText)
        menu.addItem(withTitle: L10n.lookup("Choose a Contacts account"))
        menu.addItems(withTitles: labels)
        menu.item(at: 0)?.isEnabled = false
        menu.autoenablesItems = false
        alert.accessoryView = menu
        alert.addButton(withTitle: L10n.lookup("Choose"))
        alert.addButton(withTitle: L10n.lookup("Cancel"))
        let active = alert.window
        sheet = active
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow)))
            if !Task.isCancelled, self?.sheet === active { self?.closePicker() }
        }
        defer {
            timer.cancel()
            sheet = nil
        }
        let response = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window)
        } onCancel: { [weak self] in
            Task { @MainActor in if self?.sheet === active { self?.closePicker() } }
        }
        guard expires > .now else { throw AppleFailure.timeout }
        guard response == .alertFirstButtonReturn, menu.indexOfSelectedItem > 0 else { throw AppleFailure.cancelled }
        return menu.indexOfSelectedItem - 1
    }
}
