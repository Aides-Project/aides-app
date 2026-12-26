import AidesCore
import Foundation
import Synchronization

/// A per-workspace, memory-only cache. The signed catalog has its own durable
/// store. Neither stale website copy nor a cache hit can satisfy an install.
actor CenterStore {
    typealias Fetch = @Sendable (URL, Int) async throws -> ServiceResponse

    private struct Resource: Hashable {
        static let artworkBase = "/component-artwork/v1/"
        static func endpoint(_ path: String) throws -> ServiceEndpoint {
            let base = path.hasPrefix(artworkBase) ? artworkBase : CenterDocuments.base
            return try ServiceEndpoint(official:"https://aides.dev" + base)
        }

        let path: String
        let limit: Int
        let hash: String?
        let width: Int?
        let height: Int?

        init(locale: String?) {
            path = (locale.map { CenterDocuments.base + $0 + "/" } ?? Self.artworkBase) + "index.json"
            limit = locale == nil ? CenterArtworkIndex.limit : CenterDocuments.indexLimit
            hash = nil
            width = nil
            height = nil
        }

        // Only a previously projected descriptor can reach this initializer.
        init(_ item: CJ) throws {
            let digest = try item.field("sha256")
            hash = digest
            if item["format"] == .string("webp") {
                path = Self.artworkBase + "assets/" + digest + ".webp"
            } else {
                path = try item.field("path")
            }
            guard let bytes = item["bytes"]?.intValue else { throw CenterDocuments.failure }
            limit = bytes
            width = item["width"]?.intValue
            height = item["height"]?.intValue
        }

        func load(_ fetch: Fetch) async throws -> Data {
            try Task.checkCancellation()
            let endpoint = try Self.endpoint(path)
            let url = try endpoint.validate("https://aides.dev" + path)
            let reply = try await fetch(url, limit)
            try Task.checkCancellation()
            let mime = reply.headers["content-type"]?.components(separatedBy:";").first?
                .trimmingCharacters(in:.whitespaces).lowercased()
            let data = reply.body
            let webp = path.hasPrefix(Self.artworkBase)
            let expected = width == nil ? "application/json" : webp ? "image/webp" : "image/png"
            guard reply.status == 200, mime == expected,
                  !data.isEmpty, data.count <= limit else { throw CenterDocuments.failure }
            if let hash {
                guard data.count == limit, LocalImport.digest(data) == hash else { throw CenterDocuments.failure }
            }
            if let width, let height {
                if webp {
                    _ = try CenterArtwork.checkWebP(data, width:width, height:height)
                } else {
                    _ = try CenterArtwork.checkPNG(data, width:width, height:height)
                }
            }
            return data
        }
    }

    private struct File {
        let data: Data
        let time: Date
    }

    private struct Flight {
        let id = UUID()
        var waiters: [UUID:CheckedContinuation<File,any Error>]
        var task: Task<Void,Never>?
    }

    // A reply crosses from this actor to the workspace transaction. Revoking
    // these tokens on a digest change lets that transaction check both indexes
    // alongside the accepted stamp and pairing, without another suspension.
    private final class Version: Sendable {
        let digest: String
        private let current = Mutex(true)
        init(_ digest: String) { self.digest = digest }
        func retire() { current.withLock { $0 = false } }
        func check() throws {
            guard current.withLock({ $0 }) else { throw CenterDocuments.failure }
        }
    }

    private struct Manifest {
        let version: Version
        let mapping: CenterArtworkIndex
        let time: Date
    }

    private struct Snapshot {
        let catalog: OfficialCatalog
        let version: Version
        let content: CJ
        let time: Date
    }

    private let fetch: Fetch
    private let budget: Int
    private let now: @Sendable () -> Date
    private var verified: (OfficialCatalog.Stamp, Date)?
    private var indexes = [String:Snapshot]()
    private var artwork: Manifest?
    private var cache = [Resource:File]()
    private var recent = [Resource]()
    private var used = 0
    private var active = 0
    private var queue = [Resource]()
    private var flights = [Resource:Flight]()

    init(budget: Int = 24 * 1024 * 1024, now: @escaping @Sendable () -> Date = { Date() },
         fetch: @escaping Fetch = { url, limit in
             let endpoint = try Resource.endpoint(url.path)
             return try await ServiceTransport().send(endpoint, url:url, method:"GET", limit:limit, timeout:12)
         }) {
        self.budget = budget
        self.now = now
        self.fetch = fetch
    }

    func record(_ stamp: OfficialCatalog.Stamp) {
        if let verified, stamp.revision < verified.0.revision { return }
        verified = (stamp, now())
    }

    func checkedAt(_ stamp: OfficialCatalog.Stamp) -> Date? {
        verified?.0 == stamp ? verified?.1 : nil
    }

    struct Reply: Sendable {
        let content: CJ
        let cached: Bool
        let time: Date
        let validate: @Sendable () throws -> Void
    }

    private func reply(_ content: CJ, cached: Bool, time: Date, index: Snapshot, manifest: Manifest? = nil) throws -> Reply {
        let result = Reply(content:content, cached:cached, time:time) { [now] in
            try Task.checkCancellation()
            try index.catalog.checkTime(now())
            try index.version.check()
            try manifest?.version.check()
        }
        try result.validate()
        return result
    }

    func index(locale: String, catalog: OfficialCatalog) async throws -> Reply {
        guard ["en","zh"].contains(locale) else { throw CenterDocuments.failure }
        try catalog.checkTime(now())
        let prior = indexes[locale].flatMap { $0.catalog.stamp == catalog.stamp ? $0 : nil }
        if let prior, (0..<300).contains(now().timeIntervalSince(prior.time)) {
            return try reply(prior.content, cached:true, time:prior.time, index:prior)
        }
        do {
            let file = try await download(Resource(locale:locale))
            try Task.checkCancellation()
            try catalog.checkTime(now())
            let previous = indexes[locale]
            guard previous?.catalog.stamp.revision ?? 0 <= catalog.stamp.revision else { throw CenterDocuments.failure }
            let digest = LocalImport.digest(file.data)
            let index: Snapshot
            if let previous, previous.catalog.stamp == catalog.stamp, previous.version.digest == digest {
                index = Snapshot(catalog:catalog, version:previous.version, content:previous.content, time:file.time)
            } else {
                let json = try CenterDocuments.decode(file.data, locale:locale)
                let content = try CenterDocuments.index(json, signed:catalog.entries)
                index = Snapshot(catalog:catalog, version:Version(digest), content:content, time:file.time)
                previous?.version.retire()
            }
            indexes[locale] = index
            return try reply(index.content, cached:false, time:index.time, index:index)
        } catch {
            try Task.checkCancellation()
            guard let prior else { throw CenterDocuments.failure }
            return try reply(prior.content, cached:true, time:prior.time, index:prior)
        }
    }

    func artworkIndex(locale: String, stamp: OfficialCatalog.Stamp) async throws -> Reply {
        guard let index = indexes[locale], index.catalog.stamp == stamp else { throw CenterDocuments.failure }
        try index.catalog.checkTime(now())
        let manifest: Manifest
        let cached: Bool
        if let artwork, artwork.mapping.content["center"]?[locale] == .string(index.version.digest),
           (0..<300).contains(now().timeIntervalSince(artwork.time)) {
            manifest = artwork
            cached = true
        } else {
            let previous = artwork
            do {
                let file = try await download(Resource(locale:nil))
                try Task.checkCancellation()
                try index.version.check()
                try index.catalog.checkTime(now())
                let digest = LocalImport.digest(file.data)
                if let artwork, artwork.version.digest == digest {
                    manifest = Manifest(version:artwork.version, mapping:artwork.mapping, time:file.time)
                } else {
                    let mapping = try CenterArtworkIndex(data:file.data)
                    manifest = Manifest(version:Version(digest), mapping:mapping, time:file.time)
                    artwork?.version.retire()
                }
                artwork = manifest
                cached = false
            } catch {
                try Task.checkCancellation()
                try index.version.check()
                // A disabled or malformed optional manifest falls back to PNG.
                // A newer successful refresh takes precedence over late failure.
                if let previous, artwork?.version === previous.version, artwork?.time == previous.time {
                    previous.version.retire()
                    artwork = nil
                }
                throw error
            }
        }
        let content = try manifest.mapping.project(locale:locale, digest:index.version.digest, index:index.content)
        return try reply(content, cached:cached, time:manifest.time, index:index, manifest:manifest)
    }

    func resource(_ request: CJ, locale: String, stamp: OfficialCatalog.Stamp,
                  beforeCache: @Sendable () async throws -> Void = {}) async throws -> Reply {
        guard let index = indexes[locale], index.catalog.stamp == stamp,
              let id = request["component"]?.stringValue, PackageContract.validID(id),
              let entry = index.content["entries"]?.list.first(where: { $0["id"] == .string(id) })
        else { throw CenterDocuments.failure }
        try index.catalog.checkTime(now())
        var manifest: Manifest?
        let pointer: CJ?
        if request["kind"] == .string("detail") {
            pointer = entry["detail"]
        } else {
            guard let name = request["asset"]?.stringValue, CenterDocuments.artwork[name] != nil,
                  let scale = request["scale"]?.intValue, (1...2).contains(scale) else { throw CenterDocuments.failure }
            let original = entry["assets"]?[name]?.list.first { $0["scale"] == .int(scale) }
            if request["kind"] == .string("artworkAsset") {
                guard let png = original?["sha256"]?.stringValue, request["png"] == .string(png),
                      let artwork, artwork.mapping.content["center"]?[locale] == .string(index.version.digest)
                else { throw CenterDocuments.failure }
                manifest = artwork
                pointer = artwork.mapping.file(png:png,kind:name,scale:scale)
            } else {
                pointer = original
            }
        }
        guard let pointer, pointer["sha256"] == request["sha256"] else { throw CenterDocuments.failure }
        let key = try Resource(pointer)
        let file: File
        let cached: Bool
        if let hit = cache[key] {
            recent.removeAll { $0 == key }
            recent.append(key)
            file = hit
            cached = true
        } else {
            file = try await download(key)
            cached = false
        }
        try Task.checkCancellation()
        try index.version.check()
        try manifest?.version.check()
        let content: CJ
        if key.width != nil {
            content = .string(file.data.base64EncodedString())
        } else {
            let json = try CenterDocuments.decode(file.data, locale:locale)
            content = try CenterDocuments.detail(json, entry:entry)
        }
        let result = try reply(content, cached:cached, time:file.time, index:index, manifest:manifest)
        if !cached, file.data.count <= budget {
            // Do not insert a late download until the requesting peer still
            // has access. Multiple authorized waiters share one cache entry.
            try await beforeCache()
            try result.validate()
            if cache[key] == nil {
                while used + file.data.count > budget || recent.count >= 256 {
                    used -= cache.removeValue(forKey:recent.removeFirst())?.data.count ?? 0
                }
                cache[key] = file
                recent.append(key)
                used += file.data.count
            }
        }
        return result
    }

    private func download(_ key: Resource) async throws -> File {
        let subscriber = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if var existing = flights[key], existing.waiters.count < 32 {
                    existing.waiters[subscriber] = continuation
                    flights[key] = existing
                } else if flights[key] == nil, flights.count < 64 {
                    flights[key] = Flight(waiters:[subscriber:continuation])
                    queue.append(key)
                    pump()
                } else {
                    continuation.resume(throwing:CenterDocuments.failure)
                }
            }
        } onCancel: {
            Task { await self.cancel(key, subscriber) }
        }
    }

    private func pump() {
        while active < 4, !queue.isEmpty {
            let key = queue.removeFirst()
            guard let id = flights[key]?.id else { continue }
            active += 1
            flights[key]?.task = Task {
                do {
                    let data = try await key.load(fetch)
                    finish(key, id, .success(File(data:data, time:now())))
                } catch {
                    finish(key, id, .failure(CenterDocuments.failure))
                }
            }
        }
    }

    private func cancel(_ key: Resource, _ subscriber: UUID) {
        guard let waiter = flights[key]?.waiters.removeValue(forKey:subscriber) else { return }
        waiter.resume(throwing:CancellationError())
        if flights[key]?.waiters.isEmpty == true {
            queue.removeAll { $0 == key }
            flights.removeValue(forKey:key)?.task?.cancel()
        }
    }

    private func finish(_ key: Resource, _ id: UUID, _ result: Result<File,any Error>) {
        active -= 1
        defer { pump() }
        guard let flight = flights[key], flight.id == id else { return }
        flights[key] = nil
        for waiter in flight.waiters.values { waiter.resume(with:result) }
    }
}
