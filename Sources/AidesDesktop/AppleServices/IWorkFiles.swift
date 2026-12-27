import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum IWorkFiles {
    @MainActor
    static func select(_ request: AppleSourceRequest, target: AutomationTarget) async throws -> AppleSourceSelection {
        let call = request.invocation
        try await request.check()
        guard call.authorization, !call.mutation, call.operation == "selectSource", call.caller == "view",
              call.resource.isEmpty, call.profile == target.profile, let suffix = target.nativeExtension,
              !request.actions.isEmpty, request.actions.allSatisfy({
                  AppleRoute.resolve(profile: target.profile, operation: $0) != nil
              }) else { throw AppleFailure.unauthorized }
        let access = try AppleFileRoots.shared.iWorkAccess(call)
        let actions = Set(request.actions)
        var document: URL?, image: URL?, folder: URL?
        defer { IWorkChoice(document: document, image: image, folder: folder).close() }
        if !actions.isSubset(of: ["templates", "create"]) {
            guard let type = UTType(filenameExtension: suffix) else { throw AppleFailure.unsupported }
            let title = target == .keynote ? "Choose a trusted, silent Keynote file with automatic playback off." :
                "Choose a document to open as a temporary copy."
            document = try await choose(request, title: title, types: [type],
                                        skip: actions.contains("create") ? "Create new files only" : nil)
            if document != nil, actions.contains("image") {
                image = try await choose(request, title: "Choose one picture for insertion.",
                                         types: [.png, .jpeg, .heic, .tiff], skip: "Continue without a picture")
            }
        }
        if !actions.isSubset(of: ["templates", "inspect", "open", "present", "next", "previous", "stop"]) {
            folder = try await choose(request, title: "Choose a folder for new files. Existing files are never replaced.",
                                      types: [], skip: nil)
        }
        let choice = IWorkChoice(document: document, image: image, folder: folder)
        let record: IWorkBookmark
        do { record = try await IWorkBookmark.create(choice, request: request, target: target, access: access) }
        catch let failure as AppleFailure { throw failure }
        catch is CancellationError { throw AppleFailure.cancelled }
        catch { throw AppleFailure.unavailable }
        var labels = [target.rawValue.capitalized]
        for entry in [record.document, record.image, record.folder].compactMap({ $0 }) {
            var name = entry.name
            while name.utf8.count > 63 { name.removeLast() }
            labels.append((entry.cloud ? "iCloud › " : "") + name + (name == entry.name ? "" : "…"))
        }
        return AppleSourceSelection(resourceID: record.grant.resource.uuidString, label: labels.joined(separator: ", "))
    }

    @MainActor
    private final class Skip {
        weak var panel: NSOpenPanel?
        var skipped = false

        func skip() {
            skipped = true
            panel?.cancel(nil)
        }
    }

    @MainActor
    private static func choose(_ request: AppleSourceRequest, title: String, types: [UTType], skip: String?) async throws -> URL? {
        try await request.check()
        let panel = NSOpenPanel()
        panel.canChooseFiles = !types.isEmpty
        panel.canChooseDirectories = types.isEmpty
        panel.canCreateDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.resolvesAliases = false
        panel.allowsMultipleSelection = false
        panel.allowsOtherFileTypes = false
        if !types.isEmpty { panel.allowedContentTypes = types }
        panel.title = request.invocation.component
        panel.message = L10n.lookup(title)
        let helper = Skip()
        if let skip {
            helper.panel = panel
            let button = NSHostingView(rootView: Button(L10n.lookup(skip)) { helper.skip() }
                .buttonStyle(.desktopFlat).desktopWindowStyle(accessory: true))
            button.setFrameSize(button.fittingSize)
            panel.accessoryView = button
            panel.isAccessoryViewDisclosed = true
        }
        let result = await withTaskCancellationHandler {
            await panel.begin()
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
        do { try await request.check() }
        catch {
            if result == .OK { panel.url?.stopAccessingSecurityScopedResource() }
            throw error
        }
        if helper.skipped { return nil }
        guard result == .OK, panel.urls.count == 1, let url = panel.url, url.isFileURL else { throw AppleFailure.cancelled }
        return url
    }

    static func withFiles<T: Sendable>(_ request: AppleServiceRequest, target: AutomationTarget,
                                      source: Bool, image: Bool = false, version: String? = nil, name: String? = nil,
                                      _ body: @escaping @Sendable (IWorkStage) async throws -> T) async throws -> T {
        let access = try await AppleFileRoots.shared.iWorkAccess(request.invocation)
        return try await run(request, target: target, access: access, source: source, image: image,
                             version: version, name: name, body)
    }

    static func run<T: Sendable>(_ request: AppleServiceRequest, target: AutomationTarget, access: IWorkAccess,
                                 source: Bool, image: Bool = false, version: String? = nil, name: String? = nil,
                                 _ body: @escaping @Sendable (IWorkStage) async throws -> T) async throws -> T {
        let call = request.invocation
        let operation = call.operation
        try await request.check()
        guard target.nativeExtension != nil, call.profile == target.profile,
              !["templates", "next", "previous", "stop"].contains(operation),
              source == (operation != "create"), image == (operation == "image"),
              (name == nil) == ["open", "present", "inspect"].contains(operation),
              name == call.input["name"]?.stringValue, version == call.input["version"]?.stringValue else {
            throw AppleFailure.invalid
        }
        let record: IWorkBookmark
        do { record = try await access.vault.load(call, as: IWorkBookmark.self) }
        catch { throw AppleFailure.revoked }
        let requiresVersion = source && operation != "inspect"
        guard requiresVersion ? version == record.version : version == nil else { throw AppleFailure.conflict }
        try await request.check()
        let choice: IWorkChoice
        do {
            choice = try record.open(source: source, image: image, output: name != nil, protected: await access.protected())
        } catch let failure as AppleFailure { throw failure }
        catch { throw AppleFailure.revoked }
        defer { choice.close() }
        let check: @Sendable () async throws -> Void = {
            try await request.check()
            // The initial vault load proved the exact immutable grant. Check
            // its presence without reloading bookmark secrets for every event.
            guard try await access.vault.index(record.device).contains(where: { $0.grant == record.grant })
            else { throw AppleFailure.revoked }
            try record.validate(choice, protected: await access.protected())
        }
        let scratch = try IWorkScratch()
        var preserve = false
        var candidate: URL?
        defer { scratch.cleanup(target: target, preserve: preserve, output: candidate) }
        do {
            try await check()
            let stage = try IWorkStage(request, target: target, name: name, choice: choice, record: record,
                                       scratch: scratch, validate: check)
            defer { stage.finish() }
            candidate = stage.output
            if let doc = choice.document, let entry = record.document, let input = stage.document {
                let bytes = try await entry.read(doc, expires: request.expires, check: check)
                if !entry.keynote { try IWorkFormat.native(bytes, target: target) }
                try await stage.check()
                try scratch.write(bytes, to: input)
            }
            if let picture = choice.image, let entry = record.image, let insertion = stage.image {
                let bytes = try await entry.read(picture, expires: request.expires, image: true, check: check)
                let pixels = try IWorkFormat.png(bytes, suffix: picture.pathExtension.lowercased())
                try await stage.check()
                try scratch.write(pixels, to: insertion)
            }
            try await stage.check()
            preserve = true
            do {
                let result = try await body(stage)
                preserve = operation == "open" || operation == "present"
                guard name == nil || stage.published else { throw AppleFailure.unknown }
                try await stage.check()
                return result
            } catch {
                if stage.published { throw AppleFailure.unknown }
                throw error
            }
        } catch let failure as AppleFailure { throw failure }
        catch is CancellationError { throw AppleFailure.cancelled }
        catch { throw AppleFailure.unavailable }
    }
}
