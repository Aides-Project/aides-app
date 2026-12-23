import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

extension LogFixture {
    static func ok(_ data: JSON) -> JSON { .object(["status": .string("ok"), "data": data]) }

    static func opaque(_ index: Int) -> JSON {
        .string(Data("test-reference-\(index)".utf8).base64EncodedString())
    }

    static var list: JSON {
        ok(.object(["items": .array([.object(["name": .string("Build.log"), "handle": opaque(0)])]),
                    "offset": .number(1), "more": .bool(false)]))
    }

    static func batch(_ number: Int, status: String = "ok", count: Int = 1, partial: Bool = false) -> JSON {
        let entries = (0..<count).map { index -> JSON in
            .object(["line": .number(Double(number + index)), "time": .string("2026-12-20T21:30:01Z"),
                "level": .string(index % 2 == 0 ? "error" : "info"), "source": .string("Compiler"),
                "message": .string(index == 1 ? "[redacted]" : "Build \(number + index) finished"),
                "reference": opaque(number + index)])
        }
        return ok(.object(["items": .array(entries), "cursor": opaque(100_000 + number),
                           "more": .bool(true), "partial": .bool(partial), "status": .string(status)]))
    }

    func open() async throws -> ComponentLogReader {
        await client.refresh()
        let model = ComponentLogReader()
        let current = try #require(session)
        model.reset(current)
        reply = { _ in Self.list }
        await model.run(model.ticket, client: client, binding: binding, current: { self.session })
        try #require(model.files.count == 1 && model.selected == nil && model.rows.isEmpty)
        model.selected = model.files[0].id
        return model
    }
}

@MainActor
struct ComponentLogReaderTests {
    @Test func consentAndContinuation() async throws {
        let f = LogFixture()
        let reader = try await f.open()
        #expect(f.requests.count == 1 && f.requests.first?["readOnly"] == .bool(true))
        #expect(f.requests.first?["operation"] == .string("list"))
        reader.filter = ComponentLogFilter(level: "error", keyword: "build", source: "Compiler",
            from: "2026-12-01T12:00:00+08:00", to: "2026-12-31T12:00:00.500Z")
        var count = 0
        f.reply = { _ in count += 1; return LogFixture.batch(count, partial: count == 1) }
        for mode in [ComponentLogReader.Read.first, .next] {
            reader.start(mode)
            await reader.run(reader.ticket, client: f.client, binding: f.binding, current: { f.session })
            #expect(reader.partial == (count == 1))
            #expect(reader.rows.count == 1 && reader.rows.first?.line == count)
            let request = try #require(f.requests.last)
            #expect(request["binding"] == .string("reader") && request["version"] == .number(3))
            #expect(request["operation"] == .string("page") && request["source"] == .string("rows"))
            #expect(request["readOnly"] == .bool(false))
            #expect(request["input"]?["mode"] == .string(count == 1 ? "first" : "next"))
            #expect(request["input"]?["handle"] == LogFixture.opaque(0))
            #expect(request["input"]?["cursor"] == (count == 1 ? nil : LogFixture.opaque(100_001)))
            #expect(request["input"]?["keyword"] == .string("build"))
        }
        reader.filter.from = "2027-12-01T12:00:00Z"
        #expect(!reader.canRead && reader.rows.isEmpty && !reader.loaded)
        reader.filter.from = ""
        reader.filter.keyword = String(repeating: "测", count: 43)
        #expect(!reader.canRead)
        reader.filter.keyword = ""
        reader.start(.next)
        #expect(reader.pending == nil)
    }

    @Test func followPauseResumeAndWindowBound() async throws {
        let f = LogFixture()
        let reader = try await f.open()
        var count = 0
        f.reply = { _ in
            defer { count += 1 }
            return LogFixture.batch(count * 50 + 1, count: 50)
        }
        for mode in [ComponentLogReader.Read.tail, .resume] {
            reader.start(mode)
            await reader.run(reader.ticket, client: f.client, binding: f.binding, current: { f.session },
                sleep: { delay in
                    #expect(delay == .seconds(2))
                    if count == 1 || count >= 7 { reader.pause() }
                })
            #expect(reader.paused)
        }
        #expect(f.requests.count == 8)
        #expect(f.requests[1]["input"]?["mode"] == .string("tail"))
        for (index, request) in f.requests.dropFirst(2).enumerated() {
            #expect(request["input"]?["mode"] == .string("next"))
            #expect(request["input"]?["cursor"] == LogFixture.opaque(100_001 + index * 50))
        }
        #expect(reader.rows.count == 300 && reader.rows.first?.line == 51 && reader.rows.last?.line == 350)
        #expect(reader.rows.first?.canCopy == false && reader.rows.last?.canCopy == true)
        reader.filter.level = "info"
        #expect(!reader.following && reader.rows.isEmpty)
    }

    @Test func cancellationRotationAndBadResponsesNeverExposeOldRows() async throws {
        for state in ["expiry", "filter", "pause", "denied", "rotated", "truncated", "invalid", "error"] {
            let f = LogFixture()
            let reader = try await f.open()
            f.reply = { _ in LogFixture.batch(1) }
            reader.start(.tail)
            await reader.run(reader.ticket, client: f.client, binding: f.binding, current: { f.session },
                             sleep: { _ in reader.pause() })
            try #require(reader.rows.count == 1)
            f.reply = { _ in
                switch state {
                case "expiry": f.client.invalidate()
                case "filter": reader.filter.keyword = "a"; reader.filter.keyword = ""
                case "pause": reader.pause()
                case "rotated","truncated": return LogFixture.batch(2, status: state)
                case "denied": return .object(["status": .string("denied"), "message": .string("private")])
                case "invalid": return LogFixture.ok(.object([:]))
                default: throw ServerError.invalidResponse
                }
                return LogFixture.batch(2)
            }
            reader.start(.resume)
            await reader.run(reader.ticket, client: f.client, binding: f.binding, current: { f.session },
                sleep: { _ in Issue.record("Unexpected poll"); throw CancellationError() })
            #expect(reader.pending == nil && f.requests.count == 3)
            #expect(reader.rows.count == (state == "pause" ? 1 : 0))
            if !["pause","filter"].contains(state) {
                #expect(reader.selected == nil && reader.files.isEmpty && !reader.loaded && reader.session == nil)
            }
            if ["rotated","truncated"].contains(state) { #expect(reader.failure?.rawValue == state) }
        }
    }

    @Test func copyOnlyOneCurrentOpaqueReference() async throws {
        let f = LogFixture()
        let reader = try await f.open()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        f.reply = { _ in LogFixture.batch(0, count: 3) }
        reader.start(.first)
        await reader.run(reader.ticket, client: f.client, binding: f.binding, current: { f.session })
        try #require(reader.rows.count == 3)
        let id = reader.rows[2].id
        for row in reader.rows.prefix(2) {
            #expect(!reader.copy(row.id, current: f.session, to: pasteboard))
        }
        #expect(!reader.copy(id, current: nil, to: pasteboard))
        #expect(reader.copy(id, current: f.session, to: pasteboard))
        #expect(pasteboard.string(forType: .string) == LogFixture.opaque(2).stringValue)
        reader.reset()
        #expect(!reader.copy(id, current: f.session, to: pasteboard))
        #expect(reader.rows.isEmpty && reader.files.isEmpty && reader.copied == nil)
        #expect(f.requests.count == 2)
    }

    @Test func filePaginationRequiresFreshSelectionAndClearsOnBadOffset() async throws {
        let f = LogFixture()
        await f.client.refresh()
        let reader = ComponentLogReader()
        let files = (0..<100).map { index in
            ComponentJSON.object(["name": .string("Test-\(index).log"), "handle": LogFixture.opaque(index)])
        }
        f.reply = { _ in LogFixture.ok(.object([
            "items": .array(files), "more": .bool(true), "offset": .number(100)
        ])) }
        reader.reset(f.session)
        await reader.run(reader.ticket, client: f.client, binding: f.binding, current: { f.session })
        try #require(reader.files.count == 100 && reader.nextOffset == 100)
        reader.selected = reader.files[0].id
        reader.reset(f.session, offset: 100)
        #expect(reader.selected == nil && reader.files.isEmpty)
        await reader.run(reader.ticket, client: f.client, binding: f.binding, current: { f.session })
        #expect(f.requests.last?["input"]?["offset"] == .number(100))
        #expect(reader.files.isEmpty && reader.failure == .unavailable)
    }

    @Test func widgetUsesOnlyBoundWindowAndDropsOtherFields() async throws {
        for value in [nil, 50, 200, 0, 201] {
            let f = LogFixture()
            f.window = value
            f.kind = "widget"
            f.page = f.page.updating("actions", nil).updating("dataSources", .array([
                .object(["id": .string("counts"), "operation": .string("summary")])
            ]))
            await f.client.refresh()
            let reader = ComponentLogReader()
            reader.reset(f.session)
            f.reply = { _ in
                LogFixture.ok(.object(["items": .array([.object(["errors": .number(2),
                    "asOf": .string("2026-12-01T00:00:00Z"), "name": .string("private")])])]))
            }
            await reader.run(reader.ticket, client: f.client, binding: f.binding, current: { f.session })
            if (1...200).contains(value ?? 100) {
                #expect(f.requests.count == 1)
                #expect(f.requests.first?["readOnly"] == .bool(true))
                #expect(f.requests.first?["operation"] == .string("summary"))
                #expect(f.requests.first?["input"]?["window"] == .number(Double(value ?? 100)))
                #expect(reader.summary?.items("items").first?.objectValue?.count == 2)
                #expect(reader.files.isEmpty && reader.rows.isEmpty && reader.pending == nil)
            } else {
                #expect(f.requests.isEmpty && reader.failure == .unavailable)
            }
        }
    }

    @Test func noFallbackToUnrelatedDataSource() async throws {
        let f = LogFixture()
        f.page = f.page.updating("dataSources", .array([.object(["id": .string("another"), "operation": .string("page")])]))
        await f.client.refresh()
        let reader = ComponentLogReader()
        reader.reset(f.session)
        await reader.run(reader.ticket, client: f.client, binding: f.binding, current: { f.session })
        #expect(reader.failure == .unavailable && f.requests.isEmpty)
    }
}
