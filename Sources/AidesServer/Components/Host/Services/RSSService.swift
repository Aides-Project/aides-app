import AidesCore
import Foundation

enum RSSService: ServiceAdapter {
    private static func route(_ name: String, _ callers: Set<String>, _ inputs: Set<String> = []) -> ServiceRoute {
        .init(profile:"rss", operation:name, action:name == "refresh" ? "refresh" : "read", origin:"",
              endpoint:.anonymous, methods:[], scopes:[], callers:callers, inputs:inputs.union(["resource"]))
    }

    static let routes = [
        route("timeline", ["view"], ["query"]), route("cached", ["view","widget"]),
        route("article", ["view"], ["id","version"]), route("find", ["agent"], ["query"]),
        route("extract", ["agent"], ["id","version"]), route("refresh", ["automation"])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let client = try await RSSReader(session)
        if session.route.operation == "cached" { return try await client.cached() }
        if session.route.operation == "refresh" { return try await client.refresh() }
        return try await client.read()
    }
}

private struct RSSReader: Sendable {
    static let revision = "rss.v1"
    let session: ServiceSession
    let source: RSSSource
    let key: String
    let query: String
    let selection: (id:String, version:String)?
    var operation: String { session.route.operation }

    init(_ session: ServiceSession) async throws {
        let r = session.request
        let state = await r.store.snapshot()
        guard let resource = r.selector, let workspace = state.workspaceID,
              let package = state.installed?[r.binding.component], let generation = package.generation,
              r.settings["connection"] == nil, r.settings["resources"]?.strings.contains(resource) == true,
              r.settings["operations"]?.strings.contains(session.route.operation) == true,
              r.input["resource"] == nil || r.input["resource"] == .string(resource)
        else { throw ComponentAdapterError.denied }
        if r.caller == "agent" {
            guard let basis = r.mailBasis, basis.agentVersion == 1,
                  basis.permitsTool(r.binding.id),
                  r.localModel == basis.target.provider.isLocal,
                  basis.target.provider.isLocal || (r.binding.eligible && basis.approvedCloud &&
                    basis.method != nil && basis.target.connection != nil)
            else { throw ComponentAdapterError.denied }
        }
        if ["timeline","article"].contains(session.route.operation) {
            // A manifest cannot turn an explicit foreground refresh or body
            // read into an automatically loaded data source.
            let receipt = state.components.receipts[r.id]
            guard receipt?["status"] == .string("dispatching"), receipt?["device"]?.uuid == r.device,
                  receipt?["binding"]?.uuid == r.binding.id, receipt?["operation"] == r.operation["id"],
                  receipt?["source"] == .string("view") else { throw ComponentAdapterError.denied }
        }
        if ["article","extract"].contains(session.route.operation) {
            guard let id = r.input["id"]?.stringValue, let version = r.input["version"]?.stringValue,
                  [id,version].allSatisfy({ $0.wholeMatch(of:/[a-f0-9]{64}/) != nil }) else {
                throw ComponentAdapterError.invalid
            }
            selection = (id, version)
        } else { selection = nil }
        query = r.input["query"]?.stringValue ?? ""
        guard query.utf8.count <= 128, ComponentContentText.safe(query,multiline:false),
              r.input["query"] == nil || r.input["query"]?.stringValue != nil else { throw ComponentAdapterError.invalid }
        source = try RSSSource(resource)
        // A refresh executes on the host, but its read window belongs to
        // the subscriber, even when a different device runs the rule.
        let subscriber: UUID
        if session.route.operation == "refresh" {
            guard let budget = SyncBudget.current,
                  let rule = try? state.ownedRule(budget.rule,event:r.id),
                  rule.binding == r.binding.id, rule.executionDevice == r.device
            else { throw ComponentAdapterError.denied }
            subscriber = rule.device
        } else {
            subscriber = r.device
        }
        key = try TaskBasis.fingerprint([Self.revision,workspace.uuidString,subscriber.uuidString,
            generation.uuidString, package.digest ?? "", state.componentEpoch(r.binding)?.uuidString ?? "",
            TaskBasis.fingerprint(r.binding), TaskBasis.fingerprint(r.settings), resource])
        self.session = session
        try await session.check()
    }

    private func response(tag: String?) async throws -> ServiceResponse {
        var headers = ["Accept":"application/rss+xml, application/atom+xml, application/xml, text/xml"]
        if let tag, Self.etag(tag) != nil { headers["If-None-Match"] = tag }
        try await session.check()
        let reply = try await session.transport.send(source.endpoint,url:source.url,method:"GET",headers:headers,
                                                     limit:RSSFeed.limit,timeout:15)
        try await session.check()
        if [429,503].contains(reply.status) { throw SyncFailure.rateLimited(seconds:reply.retryAfter ?? 60) }
        if reply.status == 304 {
            guard let tag, headers["If-None-Match"] == tag, reply.body.isEmpty,
                  reply.headers["etag"].map({ $0 == tag }) ?? true else { throw ComponentAdapterError.conflict }
            return reply
        }
        try reply.requireSuccess()
        guard reply.status == 200 else { throw ComponentAdapterError.invalid }
        return reply
    }

    private static func etag(_ tag: String?) -> String? {
        guard let tag, !tag.contains("://"), tag.wholeMatch(of: /(?:W\/)?"[!#-~]{0,256}"/) != nil else { return nil }
        return tag
    }

    /// Project the whole page before advancing the H5 checkpoint. Only
    /// stripped metadata, never XML, article HTML or enclosure bytes, survives.
    func refresh() async throws -> CJ {
        try await session.sync(queryVersion:Self.revision) { cursor in
            let window = RSSReadWindow.shared
            _ = try await window.begin(key)
            let reply: ServiceResponse
            do {
                reply = try await response(tag:cursor.baseline)
                await window.finish(key)
            } catch {
                await window.finish(key,failure:error)
                throw error
            }
            if reply.status == 304 { return .unchanged }
            let snapshot = try timeline(RSSFeed(reply.body,from:source))
            return .page([.upsert("feed",snapshot)], next:nil, baseline:Self.etag(reply.headers["etag"]))
        } project: { rows in
            guard var result = rows["feed"]?.objectValue, result["source"] == .string(source.address) else {
                throw ComponentAdapterError.conflict
            }
            result["asOf"] = .string(Date.now.ISO8601Format())
            return .object(result)
        }
    }

    func cached() async throws -> CJ {
        let grant = CJ.object(["resource":.string(source.address)])
        var foreground = await RSSReadWindow.shared.foreground(key)
        var latest = foreground?.snapshot
        var inputs: [CJ] = [grant]
        if session.request.settings["resources"]?.strings.count == 1 { inputs.append(.object([:])) }
        for input in inputs {
            if let sync = try await session.cachedSync(operation:"refresh",input:input,queryVersion:Self.revision),
               sync.lastRefresh >= (latest?.lastRefresh ?? 0) {
                latest = sync
                foreground = nil
            }
        }
        guard let latest, latest.result["source"] == .string(source.address), var result = latest.result.objectValue
        else { return output([], status:"unavailable", stale:true) }
        result["stale"] = .bool(latest.stale)
        if session.request.caller == "widget" {
            if let foreground { WidgetReadTiming.rss(stored: foreground.stored) }
            if (result["items"]?.list.count ?? 0) > 5 { result["status"] = .string("partial") }
            result["items"] = .array((result["items"]?.list ?? []).prefix(5).map { row in
                .object((row.objectValue ?? [:]).filter { $0.key != "summary" })
            })
        }
        return .object(result)
    }

    // The foreground reader's cache is private to the same subscriber,
    // connector grant and feed. Mark the new projection only after publication.
    private func notifyWidgets() async {
        let request = session.request
        guard request.caller == "view", let selector = request.selector,
              let snapshot = await RSSReadWindow.shared.snapshot(key),
              let result = try? TaskBasis.fingerprint(snapshot.result),
              let subscription = try? WidgetSnapshotKey(request.binding, reader: request.device,
                                                         resource: selector, state: await request.store.snapshot())
        else { return }
        let stamp = result + (snapshot.stale ? "-stale" : "")
        try? await request.store.update { current in
            guard try WidgetSnapshotKey(request.binding, reader: request.device,
                                         resource: selector, state: current) == subscription else { return }
            current.publishWidget(.rss(stamp), for: subscription)
        }
    }

    func read() async throws -> CJ {
        let cache = RSSReadWindow.shared
        let save = operation == "timeline" && query.isEmpty
        do {
            let previous = try await cache.begin(key)
            do {
                let reply = try await response(tag:save ? previous?.tag : nil)
                let result: CJ
                if reply.status == 304 {
                    guard var fields = previous?.result.objectValue else { throw ComponentAdapterError.conflict }
                    fields["asOf"] = .string(Date.now.ISO8601Format())
                    result = .object(fields)
                } else {
                    let feed = try RSSFeed(reply.body,from:source)
                    if let selection {
                        guard let entry = feed.items.first(where:{ $0.id == selection.id && $0.version == selection.version })
                        else { throw ComponentAdapterError.conflict }
                        result = try await article(entry)
                    } else { result = try timeline(feed) }
                }
                if session.request.caller == "agent" {
                    let bytes = try JSONEncoder.sortedComponent(result)
                    guard bytes.count <= 8192 else { throw ComponentAdapterError.limit }
                    _ = try ContentUse.screen(String(decoding:bytes,as:UTF8.self))
                }
                try await session.check()
                let tag = reply.status == 304 ? previous?.tag : Self.etag(reply.headers["etag"])
                await cache.finish(key, save:save ? .init(result:result,tag:tag) : nil)
                if save { await notifyWidgets() }
                return result
            } catch {
                await cache.finish(key, failure:error)
                await notifyWidgets()
                throw error
            }
        } catch SyncFailure.rateLimited(let delay) {
            return output([], status:"rateLimited", stale:true, extra:["retryAfter":.int(delay)])
        } catch ServiceTransportError.connection {
            return output([],status:"unavailable",stale:true)
        } catch ServiceTransportError.timeout {
            return output([],status:"unavailable",stale:true)
        }
    }

    private func row(_ entry: RSSItem, summary: Bool) -> CJ {
        var fields: [String:CJ] = [
            "id":.string(entry.id),"version":.string(entry.version),"title":.string(entry.title),
            "date":.string(entry.date),"link":.string(entry.link),
            "detail":.string(ServiceRowText.details([source.endpoint.host, entry.date]))
        ]
        if summary { fields["summary"] = .string(RSSFeed.clip(entry.text,384)) }
        return .object(fields)
    }

    private func timeline(_ feed: RSSFeed) throws -> CJ {
        let agent = session.request.caller == "agent"
        var rows = [CJ](), partial = feed.partial
        var bytes = agent ? 6400 : 29_000
        for entry in feed.items {
            guard query.isEmpty || entry.title.localizedCaseInsensitiveContains(query) ||
                    (!agent && entry.text.localizedCaseInsensitiveContains(query)) else { continue }
            if agent { _ = try ContentUse.screen(entry.title) }
            let item = row(entry,summary:!agent)
            bytes -= try JSONEncoder().encode(item).count + 1
            if bytes < 0 || rows.count >= (agent ? 5 : 64) { partial = true; break }
            rows.append(item)
        }
        return output(rows, status:partial ? "partial" : rows.isEmpty ? "empty" : "ok")
    }

    private func article(_ entry: RSSItem) async throws -> CJ {
        let item = row(entry,summary:false)
        if operation == "extract" {
            _ = try ContentUse.screen(entry.title)
            let text = try ContentUse.screen(entry.text)
            let excerpt = RSSFeed.clip(text,4096)
            return output([item],status:text == excerpt ? "ok" : "partial",extra:["text":.string(excerpt)])
        }
        let preview = try await ContentHost.preview(session.request,
            source: ServiceRowText.qualified(source.endpoint.host, by: entry.id),
            body:entry.content,mediaType:entry.mediaType,original:entry.link.isEmpty ? nil : entry.link)
        return output([item],status:"ok",extra:["contentPreview":preview])
    }

    private func output(_ rows: [CJ], status: String, stale: Bool = false, extra: [String:CJ] = [:]) -> CJ {
        var fields = extra
        fields["items"] = .array(rows)
        fields["source"] = .string(source.address)
        fields["asOf"] = .string(stale ? "" : Date.now.ISO8601Format())
        fields["status"] = .string(status)
        fields["stale"] = .bool(stale)
        return .object(fields)
    }
}

/// The same lease cannot bypass a live Retry-After by switching between
/// manual and scheduled refresh. Only foreground requests may use the bounded
/// in-memory timeline, bound to the entire lease and the requesting device.
/// A cold start has no foreground results; H5 handles durable subscriptions.
private actor RSSReadWindow {
    static let shared = RSSReadWindow()

    struct Page: Sendable {
        let result: CJ
        let tag: String?
        let time = Date.now
    }
    private struct Record {
        var page: Page?
        var retry = Date.distantPast
        var last = Date.now
        var failed = false
    }
    private var records = [String:Record]()
    private var active = Set<String>()

    func snapshot(_ key: String) -> SyncSnapshot? { foreground(key)?.snapshot }

    func foreground(_ key: String) -> (snapshot: SyncSnapshot, stored: Date)? {
        guard let record = records[key], let page = record.page else { return nil }
        let age = -page.time.timeIntervalSinceNow
        guard (0..<WidgetReadTiming.rssLifetime).contains(age) else { return nil }
        return (.init(result: page.result, lastRefresh: Int(page.time.timeIntervalSince1970),
                      stale: record.failed || age > WidgetReadTiming.rssAge), page.time)
    }

    func begin(_ key: String) throws -> Page? {
        records = records.filter { active.contains($0.key) || $0.value.retry > .now || $0.value.last.timeIntervalSinceNow > -86_400 }
        if let delay = records[key]?.retry.timeIntervalSinceNow, delay > 0 {
            throw SyncFailure.rateLimited(seconds:Int(delay.rounded(.up)))
        }
        guard active.count < 4, !active.contains(key) else { throw ComponentAdapterError.unavailable }
        if records.count >= 128 && records[key] == nil {
            let evictable = records.filter { !active.contains($0.key) && $0.value.retry <= .now }
            guard let victim = evictable.min(by:{ $0.value.last < $1.value.last }) else { throw ComponentAdapterError.limit }
            records[victim.key] = nil
        }
        active.insert(key)
        records[key,default:Record()].last = .now
        return records[key]?.page
    }

    func finish(_ key: String, save: Page? = nil, failure: (any Error)? = nil) {
        active.remove(key)
        if let save { records[key]?.page = save; records[key]?.failed = false }
        if let failure, case SyncFailure.rateLimited(let seconds) = failure {
            records[key]?.retry = Date.now.addingTimeInterval(Double(min(253_402_300_799,max(1,seconds))))
            records[key]?.failed = true
        } else if failure != nil && !(failure is CancellationError) { records[key]?.failed = true }
    }
}
