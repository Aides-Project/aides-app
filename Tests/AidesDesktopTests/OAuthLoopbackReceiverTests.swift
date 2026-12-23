import Darwin
import Foundation
import Testing
@testable import AidesDesktop

struct OAuthLoopbackReceiverTests {
    private typealias Listener = OAuthLoopbackReceiver
    private let state = String(repeating: "s", count: 64)
    private let issuer = "https://service.example"
    private let path = "/oauth/demo"
    private let chatPath = "/auth/callback"
    private let chatIssuer = "https://auth.openai.com"

    private func authorization(_ listener: Listener, chat: Bool = false) throws -> URL {
        var parts = try #require(URLComponents(string: chat ? chatIssuer + "/api/accounts/authorize" : issuer + "/authorize"))
        parts.queryItems = [
            .init(name: "redirect_uri", value: "http://127.0.0.1:\(listener.port)" + (chat ? chatPath : path)),
            .init(name: "state", value: state), .init(name: "client_id", value: "fixture"),
            .init(name: "response_type", value: "code"), .init(name: "code_challenge_method", value: "S256"),
            .init(name: "code_challenge", value: String(repeating: "x", count: 43))
        ]
        return try #require(parts.url)
    }

    @Test func componentUsesExactTargetAndOneShotBuffer() async throws {
        let listener = try await Listener(.component, timeout: .seconds(10))
        defer { listener.close() }
        let target = path + "?state=" + state + "&iss=" + issuer + "&code=x%2By"
        let browser = Browser(port: listener.port)
        #expect(browser.get(target)?.contains("400 Bad Request") == true)
        try listener.arm(authorizationURL: authorization(listener), callbackPath: path, issuer: issuer)
        let page = try #require(browser.get(target))
        #expect(page.contains("200 OK") && page.contains("no-store") && page.contains("no-referrer"))
        #expect(!page.contains(state) && !page.contains("x+y") && !page.contains("x%2By"))
        let reply = try await listener.receive()
        #expect(!reply.denied && reply.code == "x+y" && reply.issuer == issuer)
        #expect(reply.rawTarget == target && reply.state == state)
        await #expect(throws: Listener.Failure.invalidRequest) { try await listener.receive() }
        #expect(browser.get(target)?.contains("200 OK") != true)
    }

    @Test func chatGPTRequiresItsOwnOriginAndReturnsIssuedClient() async throws {
        let listener = try await Listener(.chatGPT, timeout: .seconds(10))
        defer { listener.close() }
        try listener.arm(authorizationURL: authorization(listener, chat: true))
        let browser = Browser(port: listener.port)
        let target = chatPath + "?state=" + state + "&code=example&client_id=fixture"
        #expect(browser.get(target + "&iss=" + issuer)?.contains("400") == true)
        #expect(browser.get(target + "&client_id=x")?.contains("400") == true)
        #expect(browser.get(target.replacingOccurrences(of: chatPath, with: path))?.contains("400") == true)
        #expect(browser.get(target + "&iss=" + chatIssuer)?.contains("200 OK") == true)
        let reply = try await listener.receive()
        #expect(reply.issuedClient == "fixture" && reply.issuer == chatIssuer && reply.code == "example")
    }
}

/// Raw local test client so malformed Host, headers, and target are not
/// normalized by a URL loader. Never follows redirects or consults a proxy.
private struct Browser {
    let port: Int

    func get(_ target: String, method: String = "GET", host: String? = nil, headers: String = "") -> String? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        var on: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout.size(ofValue: on))) == 0,
              address({ connect(fd, $0, $1) }) == 0 else { return nil }
        let authority = host ?? "127.0.0.1:\(port)"
        let request = "\(method) \(target) HTTP/1.1\r\nHost: \(authority)\r\n\(headers)\r\n"
        let count = request.utf8.count
        guard request.withCString({ send(fd, $0, count, 0) }) == count else { return nil }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 2048)
        while data.count < 4096 {
            let count = recv(fd, &bytes, 2048, 0)
            guard count > 0 else { break }
            data.append(bytes, count: count)
        }
        return String(data: data, encoding: .utf8)
    }

    func address(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        let size = MemoryLayout<sockaddr_in>.size
        var address = sockaddr_in()
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(size)) }
        }
    }
}
