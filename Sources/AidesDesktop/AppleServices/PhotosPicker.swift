import AidesCore
import AppKit
import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@MainActor
protocol PhotosChooser: AnyObject {
    func album(_ choices: [PhotosAlbum], destination: Bool, expires: Date) async throws -> PhotosAlbum
    func vision(expires: Date) async throws -> Bool
    func file(folder: Bool, expires: Date) async throws -> URL
    func photo(_ request: AppleServiceRequest) async throws -> PhotosImage
    func cancel()
}

private struct SelectedPhoto: Transferable {
    let image: PhotosImage

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            // Only consume the PhotosPicker-provided file while the system
            // owns the transfer. Keep a bounded pixel-only rendition.
            let input = try FileHandle(forReadingFrom: file.file)
            defer { try? input.close() }
            guard let data = try input.read(upToCount: PhotosImage.maxBytes + 1) else { throw AppleFailure.invalid }
            return SelectedPhoto(image: try PhotosImage(data))
        }
    }
}

private struct OnePhotoPicker: View {
    @State private var choice: PhotosPickerItem?
    @State private var presented = false
    let select: (PhotosPickerItem?) -> Void

    var body: some View {
        Button { presented = true } label: {
            Label(L10n.lookup("Select one photo"), systemImage: "photo")
        }
        .photosPicker(isPresented: $presented, selection: $choice, matching: .images,
                      preferredItemEncoding: .compatible)
        .onChange(of: presented) { _, visible in
            // Wait for both picker bindings to settle, including a dismissal
            // without a selection. Never reuse an earlier selection.
            if !visible {
                Task { @MainActor in
                    await Task.yield()
                    if !presented { select(choice) }
                }
            }
        }
    }
}

@MainActor
final class SystemPhotosChooser: PhotosChooser {
    private weak var active: NSWindow?
    private var transfer: Progress?

    func cancel() {
        transfer?.cancel()
        if let panel = active as? NSOpenPanel { panel.cancel(nil) }
        else if let alert = active { alert.sheetParent?.endSheet(alert, returnCode: .cancel) }
    }

    private func wait(_ window: NSWindow, expires: Date,
                      body: () async -> NSApplication.ModalResponse) async throws -> NSApplication.ModalResponse {
        guard active == nil else { throw AppleFailure.busy }
        guard expires > .now else { throw AppleFailure.timeout }
        try Task.checkCancellation()
        active = window
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow)))
            if !Task.isCancelled, let self, self.active === window { self.cancel() }
        }
        defer { active = nil; timeout.cancel() }
        let result = await withTaskCancellationHandler {
            await body()
        } onCancel: { [weak self] in
            Task { @MainActor in if let self, self.active === window { self.cancel() } }
        }
        guard expires > .now else { throw AppleFailure.timeout }
        try Task.checkCancellation()
        return result
    }

    private func present(_ alert: NSAlert, expires: Date) async throws -> NSApplication.ModalResponse {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, window.isVisible else { throw AppleFailure.headless }
        guard window.attachedSheet == nil else { throw AppleFailure.busy }
        alert.addButton(withTitle: L10n.lookup("Cancel")).keyEquivalent = "\u{1b}"
        return try await wait(alert.window, expires: expires) { await alert.beginSheetModal(for: window) }
    }

    func album(_ choices: [PhotosAlbum], destination: Bool, expires: Date) async throws -> PhotosAlbum {
        guard !choices.isEmpty else { throw AppleFailure.unavailable }
        let alert = NSAlert()
        alert.messageText = L10n.lookup(destination ? "Choose the receiving album" : "Choose the source album")
        alert.informativeText = L10n.lookup("Only regular albums are supported. Changes may sync through iCloud.")
        let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 28), pullsDown: false)
        menu.autoenablesItems = false
        menu.setAccessibilityLabel(alert.messageText)
        menu.addItem(withTitle: alert.messageText)
        menu.item(at: 0)?.isEnabled = false
        for (index, album) in choices.enumerated() {
            menu.addItem(withTitle: "\(index + 1) · \(album.title)")
        }
        alert.accessoryView = menu
        alert.addButton(withTitle: L10n.lookup("Choose"))
        let response = try await present(alert, expires: expires)
        let index = menu.indexOfSelectedItem - 1
        guard response == .alertFirstButtonReturn, choices.indices.contains(index) else { throw AppleFailure.cancelled }
        let selected = choices[index]
        guard choices.filter({ $0.title == selected.title }).count == 1 else { throw AppleFailure.conflict }
        return selected
    }

    func vision(expires: Date) async throws -> Bool {
        let alert = NSAlert()
        alert.messageText = L10n.lookup("Photo previews and classification")
        alert.informativeText = L10n.lookup("Previews go to the requesting device. Classification runs on this Mac only when requested.")
        let toggle = NSSwitch(frame: .zero)
        toggle.state = .off
        toggle.sizeToFit()
        let title = L10n.lookup("Allow Apple Vision classification")
        toggle.setAccessibilityLabel(title)
        let row = NSStackView(views: [NSTextField(labelWithString: title), toggle])
        row.orientation = .horizontal
        row.setFrameSize(row.fittingSize)
        alert.accessoryView = row
        alert.addButton(withTitle: L10n.lookup("Choose"))
        guard try await present(alert, expires: expires) == .alertFirstButtonReturn else { throw AppleFailure.cancelled }
        return toggle.state == .on
    }

    func file(folder: Bool, expires: Date) async throws -> URL {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = folder
        panel.canChooseFiles = !folder
        panel.resolvesAliases = false
        panel.canCreateDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        if !folder { panel.allowedContentTypes = [.jpeg, .png, .heic, .tiff] }
        panel.message = L10n.lookup(folder ? "Choose a folder for new JPEG copies. Synced folders may upload copies." :
                                    "Choose one downloaded image. Only a JPEG rendition will be retained temporarily.")
        let result: NSApplication.ModalResponse
        do { result = try await wait(panel, expires: expires) { await panel.begin() } }
        catch { panel.url?.stopAccessingSecurityScopedResource(); throw error }
        guard result == .OK, let url = panel.url else { throw AppleFailure.cancelled }
        return url
    }

    func photo(_ request: AppleServiceRequest) async throws -> PhotosImage {
        let alert = NSAlert()
        alert.messageText = L10n.lookup("Select one photo")
        alert.informativeText = L10n.lookup("The system may download the selected photo from iCloud. Location metadata will be removed.")
        var choice: PhotosPickerItem?
        let container = NSHostingView(rootView: OnePhotoPicker { [weak alert] item in
            guard let window = alert?.window else { return }
            choice = item
            window.sheetParent?.endSheet(window, returnCode: item == nil ? .cancel : .OK)
        })
        container.setFrameSize(container.fittingSize)
        alert.accessoryView = container
        guard try await present(alert, expires: request.expires) == .OK, let choice else { throw AppleFailure.cancelled }
        try await request.check()
        let (results, sink) = AsyncThrowingStream<PhotosImage, Error>.makeStream()
        let progress = choice.loadTransferable(type: SelectedPhoto.self) { result in
            switch result {
            case .success(let value?):
                sink.yield(value.image)
                sink.finish()
            case .success(nil): sink.finish(throwing: AppleFailure.unsupported)
            case .failure(let error):
                if let failure = error as? AppleFailure { sink.finish(throwing: failure) }
                else if error is CancellationError { sink.finish(throwing: AppleFailure.cancelled) }
                else { sink.finish(throwing: (error as NSError).domain == NSURLErrorDomain ? AppleFailure.offline : .unavailable) }
            }
        }
        transfer = progress
        defer { progress.cancel(); transfer = nil }
        for try await image in results {
            try await request.check()
            return image
        }
        throw AppleFailure.cancelled
    }
}
