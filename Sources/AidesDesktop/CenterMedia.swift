import AidesCore
import Foundation
import ImageIO
import Observation

/// A presentation snapshot has no authority to create an entry, select a version or
/// satisfy an install review. Only the original, authenticated index can do that.
@MainActor
@Observable
final class CenterMedia {
    private var snapshot: ComponentJSON?
    var index: ComponentJSON? { client?.epoch == epoch ? snapshot : nil }
    private(set) var cached = false
    private(set) var checkedAt = ""
    private(set) var failed = false
    private var catalog: ComponentJSON?
    private var session = UUID()
    private var locale = ""
    private var client: ComponentClient?
    private var epoch: UUID?
    private var broken = Set<String>()
    @ObservationIgnored private let requests = CenterRequests()
    @ObservationIgnored private let images = NSCache<NSString, CGImage>()
    @ObservationIgnored private var details = [String: ComponentJSON]()

    init() {
        images.countLimit = 128
        images.totalCostLimit = 24 * 1024 * 1024
    }

    func reset() {
        session = UUID()
        requests.cancel()
        snapshot = nil
        catalog = nil
        client = nil
        epoch = nil
        cached = false
        failed = false
        checkedAt = ""
        broken.removeAll()
        images.removeAllObjects()
        details.removeAll()
    }

    func load(client: ComponentClient, catalog: ComponentJSON, locale: String) async {
        guard !Task.isCancelled else { return }
        reset()
        guard catalog["centerVersion"]?.intValue == 1, ["zh", "en"].contains(locale),
              catalog["entries"]?.arrayValue != nil,
              client.catalog == nil || client.catalog?["workspaceID"] == catalog["workspaceID"] else { return }
        self.client = client
        self.epoch = client.epoch
        self.locale = locale
        self.catalog = catalog
        let token = session
        let reply = await fetch(["kind": .string("index")], key: "index")
        guard token == session, !Task.isCancelled, client.epoch == epoch else { return }
        guard let reply, let content = reply["content"], content["schemaVersion"]?.intValue == 1,
              content.text("locale") == locale, let list = content["entries"]?.arrayValue,
              reply["cached"]?.boolValue != nil else { failed = true; return }
        let official = Dictionary(grouping: catalog.items("entries"), by: \.fieldID)
        let records = Dictionary(grouping: list, by: \.fieldID)
        let matched = list.filter { record in
            let id = record.fieldID
            guard let candidates = official[id], candidates.count == 1, records[id]?.count == 1,
                  let entry = candidates.first, entry.text("repository") == "Aides-Project/comp-" + id,
                  Self.matches(record, entry: entry) else { return false }
            return true
        }
        let ids = Set(matched.map(\.fieldID))
        let features = content.items("features").filter { ids.contains($0.fieldID) }
        let daily = content.items("daily").filter { ids.contains($0.stringValue ?? "") }
        let topics = content.items("topics").compactMap { topic -> ComponentJSON? in
            var seen = Set<String>()
            let members = topic.strings("members").filter { ids.contains($0) && seen.insert($0).inserted }
            guard !members.isEmpty else { return nil }
            let image = members.contains(topic.text("imageID")) ? topic.text("imageID") : ""
            return topic.updating("members", .array(members.map(ComponentJSON.string))).updating("imageID", .string(image))
        }
        cached = reply.flag("cached")
        checkedAt = reply.text("checkedAt")
        snapshot = content.updating("entries", .array(matched)).updating("daily", .array(daily))
            .updating("features", .array(features)).updating("topics", .array(topics))
    }

    static func matches(_ content: ComponentJSON, entry: ComponentJSON) -> Bool {
        OfficialInstallRequest.validID(entry.fieldID) && entry["ownerID"]?.intValue == 368857922 &&
        (entry["repositoryID"]?.intValue ?? 0) > 0 &&
        entry.text("commit").wholeMatch(of: /[0-9a-f]{40}([0-9a-f]{24})?/) != nil &&
        entry.text("digest").wholeMatch(of: /[0-9a-f]{64}/) != nil &&
        !entry.text("version").isEmpty && !entry.text("minAidesVersion").isEmpty &&
        ["id", "ownerID", "repositoryID", "version", "commit", "digest", "minAidesVersion"].allSatisfy {
            content[$0] == entry[$0]
        }
    }

    /// Compact entry points only know the installation. Do not grant the current
    /// recommendation's artwork to a fork, damaged package or unrelated generation.
    func entry(forInstallation id: String, generation: String? = nil) -> ComponentJSON? {
        guard let catalog, index != nil, UUID(uuidString: id) != nil else { return nil }
        let entries = catalog.items("entries").filter { item in
            guard let selection = catalog["selections"]?[item.fieldID],
                  selection.text("installation") == id, ["installed", "available"].contains(selection.text("status")),
                  UUID(uuidString: selection.text("generation")) != nil else { return false }
            return generation == nil || generation == selection.text("generation")
        }
        return entries.count == 1 ? entries.first : nil
    }

    func entry(for item: ComponentJSON) -> ComponentJSON? {
        guard item.isOfficial, !item.flag("invalid"), let manifest = item["manifest"],
              let entry = entry(forInstallation: item.fieldID, generation: item.text("generation")),
              entry.fieldID == manifest.fieldID, entry["ownerID"] == item["ownerID"],
              entry["repository"] == item["repository"],
              entry["repositoryID"] == item["repositoryID"], entry["version"] == manifest["version"],
              entry["digest"] == item["digest"] else { return nil }
        return entry
    }

    private func record(for entry: ComponentJSON?) -> ComponentJSON? {
        guard let entry, let client, client.epoch == epoch, let index,
              let record = index.items("entries").first(where: { $0.fieldID == entry.fieldID }),
              Self.matches(record, entry: entry) else { return nil }
        return record
    }

    func detail(for entry: ComponentJSON) async -> ComponentJSON? {
        guard !Task.isCancelled, let descriptor = record(for: entry)?["detail"],
              let digest = descriptor["sha256"]?.stringValue, digest.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              descriptor.text("path") == "/component-center/v1/details/" + digest + ".json",
              (1...524288).contains(descriptor["bytes"]?.intValue ?? 0) else { return nil }
        let key = entry.fieldID + ":" + digest
        if let result = details[key] { return result }
        // The server verified the digest over the original bytes, before JSON projection.
        guard let reply = await fetch(["kind": .string("detail"), "component": .string(entry.fieldID),
                                      "sha256": .string(digest)], key: key),
              let content = reply["content"], content["schemaVersion"]?.intValue == 1,
              content.text("locale") == locale, Self.matches(content, entry: entry) else { return nil }
        let history = content.items("history").compactMap { row -> ComponentJSON? in
            let version = row.text("version")
            guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil else { return nil }
            let url = "https://github.com/Aides-Project/comp-" + entry.fieldID + "/releases/tag/v" + version
            return row.text("releaseURL") == url ? row : row.updating("releaseURL", .string(""))
        }
        let result = content.updating("history", .array(history))
        if details.count >= 12 { details.removeAll(keepingCapacity: true) }
        details[key] = result
        return result
    }

    func hasArt(for entry: ComponentJSON?, kind: String) -> Bool {
        asset(for: entry, kind: kind, scale: 2) != nil
    }

    func asset(for entry: ComponentJSON?, kind: String, scale: Int) -> CenterAsset? {
        guard let entry, let assets = record(for: entry)?["assets"] else { return nil }
        let options = assets.items(kind).compactMap { item -> CenterAsset? in
            guard !broken.contains(item.text("sha256")) else { return nil }
            return CenterAsset(item, kind: kind, component: entry.fieldID, session: session)
        }
        return options.first { $0.scale == scale } ?? options.first
    }

    func image(for asset: CenterAsset) async -> CGImage? {
        guard session == asset.session, let client, client.epoch == epoch, !Task.isCancelled else { return nil }
        let key = (asset.digest + ":" + String(asset.bytes)) as NSString
        if let result = images.object(forKey: key), result.width == asset.width, result.height == asset.height {
            return result
        }
        let response = await fetch(asset.payload, key: asset.digest)
        guard session == asset.session, client.epoch == epoch, !Task.isCancelled else { return nil }
        guard let encoded = response?["content"]?.stringValue,
              let image = await asset.decode(encoded) else {
            if !Task.isCancelled, session == asset.session { broken.insert(asset.digest) }
            return nil
        }
        guard session == asset.session, client.epoch == epoch, !Task.isCancelled else { return nil }
        images.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }

    private func fetch(_ fields: ComponentClient.Payload, key: String) async -> ComponentJSON? {
        guard let client, let catalog, client.epoch == epoch else { return nil }
        let token = session
        var payload = fields
        payload["locale"] = .string(locale)
        payload["workspaceID"] = catalog["workspaceID"]
        guard let reply = await requests.get(key, client: client, payload: payload),
              !Task.isCancelled, token == session, client.epoch == epoch,
              reply["workspaceID"] == nil || reply["workspaceID"] == catalog["workspaceID"],
              reply["catalogRevision"] == nil || reply["catalogRevision"] == catalog["catalogRevision"]
        else { return nil }
        return reply
    }
}

/// Coalesce visible consumers. Cancel queued and running work as soon as the
/// last consumer leaves. The App Server maintains its own bounded cache.
@MainActor
private final class CenterRequests {
    private final class Request {
        var consumers = [UUID: CheckedContinuation<ComponentJSON?, Never>]()
        var task: Task<Void, Never>?
        let client: ComponentClient
        let payload: ComponentClient.Payload
        init(_ client: ComponentClient, _ payload: ComponentClient.Payload) {
            self.client = client
            self.payload = payload
        }
    }

    private var requests = [String: Request]()
    private var queue = [String]()
    private var active = Set<ObjectIdentifier>()

    func get(_ key: String, client: ComponentClient, payload: ComponentClient.Payload) async -> ComponentJSON? {
        guard !Task.isCancelled else { return nil }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let request = requests[key] {
                    request.consumers[id] = continuation
                } else {
                    let request = Request(client, payload)
                    request.consumers[id] = continuation
                    requests[key] = request
                    queue.append(key)
                    start()
                }
            }
        } onCancel: {
            Task { @MainActor in
                guard let request = self.requests[key], let consumer = request.consumers.removeValue(forKey: id) else { return }
                consumer.resume(returning: nil)
                if request.consumers.isEmpty {
                    request.task?.cancel()
                    self.requests[key] = nil
                    self.queue.removeAll { $0 == key }
                    self.start()
                }
            }
        }
    }

    private func start() {
        while !queue.isEmpty, active.count < 4 {
            let key = queue.removeFirst()
            guard let request = requests[key] else { continue }
            // Cancellation can arrive before the transport finishes. A disappearing
            // row releases its consumer immediately, but keeps its slot until then.
            let slot = ObjectIdentifier(request)
            active.insert(slot)
            request.task = Task {
                defer {
                    active.remove(slot)
                    start()
                }
                let result = try? await request.client.request("center", request.payload)
                guard requests[key] === request else { return }
                requests[key] = nil
                for consumer in request.consumers.values { consumer.resume(returning: result) }
            }
        }
    }

    func cancel() {
        for request in requests.values {
            request.task?.cancel()
            for consumer in request.consumers.values { consumer.resume(returning: nil) }
        }
        requests.removeAll()
        queue.removeAll()
        active.removeAll()
    }
}
