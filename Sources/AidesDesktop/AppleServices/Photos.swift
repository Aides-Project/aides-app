import AidesCore
import Foundation

@MainActor
final class ApplePhotosAdapter: NSObject, AppleServiceAdapter {
    let profile = "apple.photos"
    private let roots: AppleFileRoots
    private let library: any PhotosLibrary
    private let chooser: any PhotosChooser
    private var tickets = [UUID: PhotosTicket]()
    private var timer: Task<Void, Never>?

    init(roots: AppleFileRoots = .shared, library: any PhotosLibrary = SystemPhotosLibrary(),
         chooser: any PhotosChooser = SystemPhotosChooser()) {
        self.roots = roots
        self.library = library
        self.chooser = chooser
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(revoked(_:)),
                                               name: AppleFileRoots.didRevoke, object: nil)
    }

    @objc private func revoked(_ notification: Notification) {
        guard let id = notification.object as? UUID else { return }
        tickets = tickets.filter { $0.value.grant.resource != id }
    }

    func disconnect() {
        tickets.removeAll()
        timer?.cancel()
        timer = nil
        chooser.cancel()
    }

    func status() async -> AppleServiceStatus {
        let access = library.access
        // Denied add/library access must not block the system photo picker.
        if access.albums != .authorized { tickets = tickets.filter { $0.value.asset == nil } }
        return .init(profile: profile, access: access.albums == .authorized ? .authorized : .limited,
                     operations: access.operations)
    }

    private func issue(_ ticket: PhotosTicket) {
        tickets = tickets.filter { $0.value.expires > .now }
        tickets[ticket.id] = ticket
        while tickets.count > 512 || tickets.values.reduce(0, { $0 + ($1.image?.jpeg.count ?? 0) }) > 32 << 20 {
            guard let first = tickets.values.min(by: { $0.expires < $1.expires }) else { break }
            tickets[first.id] = nil
        }
        if timer == nil {
            timer = Task { [weak self] in
                while let date = self?.tickets.values.map(\.expires).min() {
                    do { try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow))) }
                    catch { return }
                    self?.tickets = self?.tickets.filter { $0.value.expires > .now } ?? [:]
                }
                self?.timer = nil
            }
        }
    }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        try PhotosGrant.validate(request)
        let access = try roots.photosAccess(request.invocation)
        let actions = Set(request.actions)
        let needsAlbums = !actions.isDisjoint(with: PhotosGrant.albumActions)
        try await request.check()
        if needsAlbums || actions.contains("import") {
            if (needsAlbums ? library.access.albums : library.access.adding) == .notDetermined {
                await library.authorize(albums: needsAlbums)
                try await request.check()
            }
            guard (!needsAlbums || library.access.albums == .authorized),
                  (!actions.contains("import") || library.access.adding == .authorized)
            else { throw AppleFailure.unauthorized }
        }
        var album: PhotosAlbum?, destination: PhotosAlbum?, folder: IWorkEntry?
        var labels = ["Photos"]
        if actions.contains("pick") { labels.append(L10n.lookup("Single photo selection")) }
        if actions.contains("list") {
            let albums = try await library.albums()
            try await request.check()
            let sources = albums.filter { !actions.contains("removefromalbum") || $0.canRemove }
            let source = try await chooser.album(sources, destination: false, expires: request.expires)
            guard sources.contains(source) else { throw AppleFailure.unauthorized }
            album = source
            labels.append(source.title)
            try await request.check()
            if actions.contains("addtoalbum") {
                let options = albums.filter { $0.canAdd && $0.identifier != source.identifier }
                let target = try await chooser.album(options, destination: true, expires: request.expires)
                guard options.contains(target), target.title != source.title else { throw AppleFailure.conflict }
                destination = target
                labels[labels.count - 1] = source.title + " → " + target.title
                try await request.check()
            }
        }
        let vision = actions.contains("get") ? try await chooser.vision(expires: request.expires) : false
        if vision { labels.append("Apple Vision") }
        try await request.check()
        if actions.contains("export") {
            let choice = try await chooser.file(folder: true, expires: request.expires)
            do { try await request.check() } catch { choice.stopAccessingSecurityScopedResource(); throw error }
            let entry = try await PhotosFiles.folder(choice, access: access)
            folder = entry
            labels.append((entry.cloud ? "iCloud › " : "") + entry.name)
        }
        let grant = try PhotosGrant(request, album: album, destination: destination, folder: folder, vision: vision)
        let label = labels.joined(separator: ", ")
        guard label.utf8.count <= 256 else { throw AppleFailure.tooLarge }
        try await request.check()
        if let album { try await library.check(album, asset: nil) }
        if let destination { try await library.check(destination, asset: nil) }
        guard actions.isSubset(of: library.access.operations) else { throw AppleFailure.revoked }
        _ = try access.protected()
        try await access.vault.insert(grant, expires: request.expires)
        do {
            try await request.check()
            _ = try access.protected()
        } catch {
            try? await access.vault.discard(grant.grant, device: grant.device)
            throw error
        }
        return .init(resourceID: grant.grant.resource.uuidString, label: label)
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        do {
            let operation = try PhotosOperation(request.invocation)
            let access = try roots.photosAccess(request.invocation)
            try await request.check()
            let grant = try await access.vault.load(request.invocation, as: PhotosGrant.self)
            do {
                _ = try access.protected()
                try await request.check()
                let output = try await perform(operation, grant: grant, access: access, request: request)
                do {
                    try await request.check()
                    _ = try access.protected()
                } catch {
                    throw request.invocation.mutation && request.invocation.operation != "pick" ? AppleFailure.unknown : error
                }
                return output
            } catch AppleFailure.revoked {
                // Restoration before the next capability probe must not revive old selections.
                tickets = tickets.filter { $0.value.grant != grant.grant }
                throw AppleFailure.revoked
            }
        } catch let failure as AppleFailure { throw failure }
        catch is CancellationError { throw AppleFailure.cancelled }
        catch { throw AppleFailure.unavailable }
    }

    private func perform(_ op: PhotosOperation, grant: PhotosGrant, access: IWorkAccess,
                         request: AppleServiceRequest) async throws -> ComponentJSON {
        let call = request.invocation
        switch op {
        case .pick(let source):
            tickets = tickets.filter {
                $0.value.grant != grant.grant || $0.value.origin != call.origin ||
                $0.value.project != call.project || $0.value.source == .album
            }
            let image: PhotosImage
            if source == .file {
                let url = try await chooser.file(folder: false, expires: request.expires)
                image = try await PhotosFiles.read(url, access: access, request: request)
            } else { image = try await chooser.photo(request) }
            try await request.check()
            let ticket = PhotosTicket(grant: grant.grant, origin: call.origin, project: call.project,
                                      source: source, asset: nil, image: image)
            issue(ticket)
            return ticket.output(status: "local", vision: grant.vision)
        case .list(let query):
            guard let album = grant.album else { throw AppleFailure.revoked }
            let page = try await library.page(query, in: album)
            try await request.check()
            try await library.check(album, asset: nil)
            guard page.items.count <= PhotosPage.size, !page.more || query.offset < 100_000 else {
                throw AppleFailure.tooLarge
            }
            let rows = page.items.map { asset in
                let ticket = PhotosTicket(grant: grant.grant, origin: call.origin, project: call.project,
                                          source: .album, asset: asset, image: nil)
                issue(ticket)
                return ticket.output(status: "unknown", vision: grant.vision)
            }
            return .object(["items": .array(rows), "more": .bool(page.more),
                            "offset": .number(Double(query.offset + rows.count))])
        case .createAlbum(let name):
            let status = try await library.commit(.createAlbum(name), request: request)
            return .object(["status": .string(status), "name": .string(name)])
        case .save(let ref):
            let item = try resolve(ref, grant, call)
            guard let image = item.image, item.asset == nil else { throw AppleFailure.unauthorized }
            // A lost receipt must never leave a second usable import.
            tickets[ref.id] = nil
            let status = try await library.commit(.save(image), request: item.limiting(request))
            return .object(["status": .string(status)])
        case .add(let ref), .remove(let ref):
            let item = try resolve(ref, grant, call)
            guard let asset = item.asset, let album = grant.album else { throw AppleFailure.unauthorized }
            let target = call.operation == "addtoalbum" ? grant.destination : nil
            guard (target != nil) == (call.operation == "addtoalbum") else { throw AppleFailure.revoked }
            tickets[ref.id] = nil
            let status = try await library.commit(.membership(album, asset, destination: target), request: item.limiting(request))
            return .object(["status": .string(status)])
        case .get(let ref, let mode):
            let item = try resolve(ref, grant, call)
            guard mode != .classify || grant.vision else { throw AppleFailure.unauthorized }
            let image = try await read(item, grant: grant)
            try await validate(ref, grant, request)
            guard let image else { return item.output(status: "cloudOnly", vision: grant.vision) }
            let extra = try await project(image, mode: mode)
            try await validate(ref, grant, request)
            return item.output(status: "local", vision: grant.vision, extra: extra)
        case .export(let ref, let name):
            let item = try resolve(ref, grant, call)
            guard let image = try await read(item, grant: grant) else { throw AppleFailure.offline }
            let limited = item.limiting(request)
            try await PhotosFiles.save(image, name: name, grant: grant, access: access, request: limited) {
                try await self.validate(ref, grant, limited)
            }
            return .object(["status": .string("verified"), "name": .string(name)])
        }
    }

    private func resolve(_ ref: PhotosSelection, _ grant: PhotosGrant, _ call: AppleInvocation) throws -> PhotosTicket {
        guard let ticket = tickets[ref.id] else { throw AppleFailure.conflict }
        try ticket.resolve(ref, grant: grant, call: call)
        return ticket
    }

    private func validate(_ ref: PhotosSelection, _ grant: PhotosGrant, _ request: AppleServiceRequest) async throws {
        try await request.check()
        let ticket = try resolve(ref, grant, request.invocation)
        if let asset = ticket.asset, let album = grant.album { try await library.check(album, asset: asset) }
    }

    private func read(_ ticket: PhotosTicket, grant: PhotosGrant) async throws -> PhotosImage? {
        if let image = ticket.image { return image }
        guard let asset = ticket.asset, let album = grant.album else { throw AppleFailure.revoked }
        return try await library.image(asset, in: album)
    }

    @concurrent
    private func project(_ image: PhotosImage, mode: PhotosMode) async throws -> [String: ComponentJSON] {
        try image.project(mode)
    }
}
