import AidesCore
import CryptoKit
import Foundation

@MainActor
final class AppleMusicAdapter: AppleServiceAdapter {
    let profile = "apple.music"
    private let service: any MusicLibraryService
    private var handles = MusicHandles()
    private var session = UUID()
    private var revisionKey = SymmetricKey(size: .bits256)

    init(service: any MusicLibraryService = SystemMusicLibrary()) { self.service = service }

    func disconnect() {
        session = UUID()
        handles = MusicHandles()
        revisionKey = SymmetricKey(size: .bits256)
    }

    func status() async -> AppleServiceStatus {
        let access = service.access
        if access != .authorized { handles = MusicHandles() }
        guard access != .unavailable else { return AppleServiceStatus(profile: profile, access: access) }
        let version = service.musicVersion
        let operations = LibraryMusicOperation.operations.filter { $0 != "open" || version != nil }
        return AppleServiceStatus(profile: profile, access: access, version: version, operations: operations)
    }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let call = request.invocation
        guard call.profile == profile, call.authorization, !call.mutation, call.operation == "selectSource",
              call.caller == "view", call.resource.isEmpty, !request.actions.isEmpty,
              call.input == .object(["actions": .array(request.actions.map(ComponentJSON.string))]),
              Set(request.actions).count == request.actions.count,
              Set(LibraryMusicOperation.operations).isSuperset(of: request.actions) else { throw AppleFailure.invalid }
        let expected = session
        do {
            try await request.check()
            guard expected == session else { throw AppleFailure.revoked }
            guard service.access != .unavailable, !request.actions.contains("open") || service.musicVersion != nil
            else { throw AppleFailure.unavailable }
            if service.access == .notDetermined {
                await service.authorize()
                try await request.check()
            }
            guard expected == session, service.access == .authorized else { throw AppleFailure.unauthorized }
            let credentials = try await service.credentials()
            try await request.check()
            guard expected == session, service.access == .authorized else { throw AppleFailure.revoked }
            let source = MusicScope.reference(call, actions: request.actions, authorization: credentials.user)
            return AppleSourceSelection(resourceID: source, label: "Apple Music")
        } catch { throw Self.failure(error) }
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        let call = request.invocation
        let run = Run(request: request, session: session)
        let operation = try LibraryMusicOperation(call)
        do {
            let output: ComponentJSON
            switch operation {
            case let .browse(kind, query, window):
                let result = try await fetch(.browse(kind, query, window), run)
                output = .object(page(result, window, call))
            case let .get(id, window):
                output = try await details(id, window, run)
            case let .open(id, name):
                let key = try handles.resolve(id, for: call)
                guard service.musicVersion != nil, key.kind != .video else { throw AppleFailure.unavailable }
                guard try await item(key, run).name == name else { throw AppleFailure.conflict }
                let endpoint = MusicEndpoint.catalog(key)
                let detail = try endpoint.detailURL(await send(endpoint, run))
                _ = try await checkedAccess(run)
                try await service.locate(detail)
                run.sent = true
                output = .object(["opened": .bool(true)])
            case .create(let name):
                output = try await create(name, run)
            case .append(let selection):
                output = try await append(selection, run)
            }
            _ = try await checkedAccess(run)
            return output
        } catch {
            if run.sent { throw AppleFailure.unknown }
            throw Self.failure(error)
        }
    }

    private static func failure(_ error: Error) -> AppleFailure {
        if let failure = error as? AppleFailure { return failure }
        if error is CancellationError { return .cancelled }
        if let network = error as? URLError {
            switch network.code {
            case .cancelled: return .cancelled
            case .timedOut: return .timeout
            case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost: return .offline
            default: break
            }
        }
        return .unavailable
    }

    private final class Run {
        let request: AppleServiceRequest
        let session: UUID
        var sent = false
        init(request: AppleServiceRequest, session: UUID) {
            self.request = request
            self.session = session
        }
    }

    private func checkedAccess(_ run: Run) async throws -> LibraryMusicAccess {
        try await run.request.check()
        guard session == run.session, service.access == .authorized else { throw AppleFailure.revoked }
        let credentials = try await service.credentials()
        try await run.request.check()
        guard session == run.session, service.access == .authorized,
              MusicScope.permits(run.request.invocation, authorization: credentials.user) else { throw AppleFailure.revoked }
        return credentials
    }

    private func send(_ endpoint: MusicEndpoint, _ run: Run) async throws -> Data {
        let access = try await checkedAccess(run)
        let write = endpoint.expectedStatus != 200
        let data: Data
        do {
            data = try await service.send(endpoint, using: access)
            if write { run.sent = true }
        } catch let failure as AppleFailure {
            throw failure
        } catch {
            if write { throw AppleFailure.unknown }
            throw error
        }
        try await run.request.check()
        guard session == run.session, service.access == .authorized else { throw AppleFailure.revoked }
        return data
    }

    private func fetch(_ endpoint: MusicEndpoint, _ run: Run) async throws -> MusicMetadataPage {
        try endpoint.metadata(await send(endpoint, run))
    }

    private func item(_ key: LibraryMusicKey, _ run: Run) async throws -> MusicMetadata {
        guard let result = try await fetch(.item(key), run).items.first else { throw AppleFailure.conflict }
        return result
    }

    private func page(_ result: MusicMetadataPage, _ window: MusicWindow, _ call: AppleInvocation) -> [String: ComponentJSON] {
        let next = window.offset + result.items.count
        let items = result.items.map { $0.row(handles.issue($0.key, for: call)) }
        return ["items": .array(items), "hasMore": .bool(result.more && next <= 10_000), "next": .number(Double(next))]
    }

    private func details(_ id: String, _ window: MusicWindow, _ run: Run) async throws -> ComponentJSON {
        let call = run.request.invocation
        let key = try handles.resolve(id, for: call)
        let metadata = try await item(key, run)
        var revision = ""
        var result = MusicMetadataPage(items: [], more: false)
        if metadata.editable, MusicScope.actions(call).contains("append"),
           let tracks = try await snapshot(key, run, limit: 250) {
            revision = try fingerprint(id, metadata, tracks)
            let items = Array(tracks.dropFirst(window.offset).prefix(window.limit))
            result = MusicMetadataPage(items: items, more: window.offset + items.count < tracks.count)
        } else if key.kind.children != nil {
            result = try await fetch(.children(key, window), run)
        }
        var output = page(result, window, call)
        output["item"] = metadata.row(id)
        output["revision"] = .string(revision)
        return .object(output)
    }

    // Only editable playlists need a bounded, complete membership fingerprint.
    // On larger lists, keep ordinary paginated browsing without offering append.
    private func snapshot(_ key: LibraryMusicKey, _ run: Run, limit: Int) async throws -> [MusicMetadata]? {
        var tracks = [MusicMetadata]()
        for _ in 0..<3 {
            let window = MusicWindow(offset: tracks.count, limit: min(limit - tracks.count, 100))
            let result = try await fetch(.children(key, window), run)
            tracks += result.items
            if !result.more { return tracks }
            if tracks.count == limit { return nil }
        }
        return nil
    }

    private func fingerprint(_ id: String, _ playlist: MusicMetadata, _ tracks: [MusicMetadata]) throws -> String {
        let fields = [id, playlist.key.path, playlist.name, String(playlist.isPublic)] + tracks.map(\.key.path)
        let digest = HMAC<SHA256>.authenticationCode(for: try JSONEncoder().encode(fields), using: revisionKey)
        return Data(digest).base64EncodedString()
    }

    private func create(_ name: String, _ run: Run) async throws -> ComponentJSON {
        guard let created = try await fetch(.create(name), run).items.first,
              created.name == name, created.editable, !created.isPublic else { throw AppleFailure.unknown }
        let fresh = try await item(created.key, run)
        guard fresh == created, try await snapshot(created.key, run, limit: 1)?.isEmpty == true
        else { throw AppleFailure.unknown }
        let id = handles.issue(created.key, for: run.request.invocation)
        return .object(["item": fresh.row(id), "verified": .bool(true)])
    }

    private func append(_ selection: MusicAppend, _ run: Run) async throws -> ComponentJSON {
        let call = run.request.invocation
        let key = try handles.resolve(selection.playlist, for: call)
        let song = try handles.resolve(selection.song, for: call)
        guard key.kind == .playlist, song.kind == .song else { throw AppleFailure.invalid }
        let playlist = try await item(key, run)
        guard playlist.editable else { throw AppleFailure.unauthorized }
        guard playlist.name == selection.name, playlist.isPublic == selection.isPublic else { throw AppleFailure.conflict }
        // Resolve the song before the final membership and visibility checks.
        // Apple Music has no conditional append. Verify the exact sequence again
        // after writing and never resend an ambiguous change.
        let selected = try await item(song, run)
        guard selected.name == selection.title, selected.artist == selection.artist,
              let before = try await snapshot(key, run, limit: 250),
              try fingerprint(selection.playlist, playlist, before) == selection.revision,
              try await item(key, run) == playlist else { throw AppleFailure.conflict }
        _ = try await send(.append(key, song), run)
        let fresh = try await item(key, run)
        guard fresh == playlist, let after = try await snapshot(key, run, limit: 251),
              after.map(\.key) == before.map(\.key) + [song],
              after.last?.name == selection.title, after.last?.artist == selection.artist
        else { throw AppleFailure.unknown }
        return .object(["item": fresh.row(selection.playlist), "verified": .bool(true)])
    }
}
