import Foundation
import Synchronization
import Testing
import Vapor
@testable import AidesServer

struct PrivateHTTPTests {
    private final class Capture: Sendable {
        let entries = Mutex<[String]>([])
    }

    private struct Handler: LogHandler {
        let capture: Capture
        var logLevel = Logger.Level.trace
        var metadata: Logger.Metadata = [:]
        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }

        func log(event: LogEvent) {
            var entry = event.message.description
            if !metadata.isEmpty { entry += String(describing: metadata) }
            if let fields = event.metadata, !fields.isEmpty { entry += String(describing: fields) }
            if let error = event.error { entry += String(describing: error) }
            capture.entries.withLock { $0.append(entry) }
        }
    }

    private struct SyntheticError: Error {
        let contents: String
    }

    @Test func httpLogsOnlyStatusEvenWithTracingAndErrors() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": root.path]))
        let app = try await Application.make(.testing)
        let capture = Capture()
        app.logger = Logger(label: "test") { _ in Handler(capture: capture) }
        configureRoutes(app, service: service)
        app.get("probe", ":locator") { request -> String in
            request.logger.error("private diagnostic")
            return "ok"
        }
        app.get("decode") { _ -> String in
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "private decoding"))
        }
        app.get("unexpected") { _ -> String in
            throw SyntheticError(contents: "private detail")
        }

        let server = app.http.server.shared
        do {
            try await server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(server.localAddress?.port)
            let client = URLSession(configuration: .ephemeral)
            defer { client.invalidateAndCancel() }
            let task = UUID().uuidString, card = UUID().uuidString
            capture.entries.withLock { $0.removeAll() }
            func send(_ path: String, status: Int, body: String? = nil) async throws -> String {
                let url = try #require(URL(string: "http://127.0.0.1:\(port)/\(path)?after=private-query"))
                var request = URLRequest(url: url)
                request.setValue("Bearer private-token", forHTTPHeaderField: "Authorization")
                request.setValue("private-agent", forHTTPHeaderField: "User-Agent")
                request.setValue("private-id", forHTTPHeaderField: "X-Request-Id")
                if let body {
                    request.httpMethod = "POST"
                    request.httpBody = Data(body.utf8)
                }
                let (data, response) = try await client.data(for: request)
                let http = try #require(response as? HTTPURLResponse)
                #expect(http.statusCode == status)
                if status >= 400 {
                    #expect(http.value(forHTTPHeaderField: "Cache-Control") == "no-store")
                }
                return String(decoding: data, as: UTF8.self)
            }

            #expect(try await send("probe/private%2Dlocator", status: 200) == "ok")
            let denied = try await send("api/v1/chat/\(task)/cards/\(card)/action", status: 401, body: "private body")
            #expect(denied.contains("Pair this device to continue."))
            _ = try await send("unknown/\(task)", status: 404)
            let malformed = try await send("decode", status: 400)
            let unexpected = try await send("unexpected", status: 500)
            #expect(!malformed.contains("private"))
            #expect(!unexpected.contains("private"))
            let entries = capture.entries.withLock { $0 }
            let expected = [200, 401, 404, 400, 500].map { "HTTP response \($0)" }
            // Do not dump captured request details on a failing assertion.
            let onlyStatus = entries == expected
            #expect(onlyStatus)
        } catch {
            await server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        await server.shutdown()
        try await app.asyncShutdown()
    }
}
