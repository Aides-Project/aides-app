import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatGPTBrowserSignInTests {
    typealias SignIn = ChatGPTBrowserSignIn

    @MainActor private final class Service {
        enum Scenario {
            case accept, denied, malformed, expired, oldHost, interrupted, uncertain, cancelled
        }

        let scenario: Scenario
        let id = UUID()
        var starts = 0
        var opens = 0
        var finishes = 0
        var queries = 0
        var cancellations = 0
        var reloads = 0
        var delivered = false
        var port = 0
        var revision: Int?
        var expectedID: UUID?
        let csrf = UUID().uuidString.lowercased()
        let value = UUID().uuidString

        init(_ scenario: Scenario) { self.scenario = scenario }

        var subject: SignIn {
            SignIn(start: { [self] form in
                starts += 1
                port = form.port
                revision = form.expectedRevision
                expectedID = form.expectedID
                if scenario == .oldHost { throw ServerError.response(status: 404, message: "fixture") }
                var url = URLComponents(string: "https://auth.openai.com/api/accounts/authorize")!
                let params = [
                    "client_id": "dynamic_agent_client", "agent_name_hint": "Aides", "response_type": "code",
                    "redirect_uri": "http://127.0.0.1:\(port)/auth/callback", "state": csrf,
                    "nonce": UUID().uuidString, "ext_agent_host_id": "urn:uuid:" + UUID().uuidString,
                    "resource": scenario == .malformed ? "https://unexpected.example.test" : "https://api.openai.com/v1",
                    "code_challenge": String(repeating: "a", count: 43), "code_challenge_method": "S256",
                    "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
                ]
                url.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
                return SignIn.Flow(id: id, url: try #require(url.url),
                                   expiresAt: .now.addingTimeInterval(scenario == .expired ? -1 : 60))
            }, finish: { [self] flowID, form in
                finishes += 1
                delivered = flowID == id && form.state == csrf && form.code == value &&
                    form.clientID == "synthetic" && form.issuer == "https://auth.openai.com" &&
                    form.callbackTarget.hasPrefix("/auth/callback?") && !form.denied
                if scenario == .interrupted || scenario == .uncertain { throw URLError(.networkConnectionLost) }
                return AppState()
            }, status: { [self] flowID in
                queries += 1
                guard flowID == id else { throw ServerError.invalidResponse }
                if scenario == .uncertain { throw URLError(.cannotConnectToHost) }
                return SignIn.Status(status: scenario == .cancelled ? .cancelled : .connected)
            }, cancel: { [self] flowID in
                if flowID == id { cancellations += 1 }
            }, reload: { [self] in
                reloads += 1
                return AppState()
            })
        }

        // Deliver a synthetic callback to the actual per-attempt listener.
        // Never open the authorization URL or contact an external provider.
        func open(_ url: URL) -> Bool {
            opens += 1
            guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let redirect = items.first(where: { $0.name == "redirect_uri" })?.value,
                  redirect == "http://127.0.0.1:\(port)/auth/callback",
                  var destination = URLComponents(string: redirect) else { return false }
            if scenario == .cancelled { return true }
            destination.queryItems = [
                URLQueryItem(name: "state", value: csrf),
                URLQueryItem(name: "iss", value: "https://auth.openai.com"),
                URLQueryItem(name: "client_id", value: "synthetic"),
                scenario == .denied ? URLQueryItem(name: "error", value: "access_denied")
                                    : URLQueryItem(name: "code", value: value)
            ]
            guard let callback = destination.url else { return false }
            Task {
                let config = URLSessionConfiguration.ephemeral
                config.urlCache = nil
                config.httpCookieStorage = nil
                config.urlCredentialStorage = nil
                let session = URLSession(configuration: config)
                defer { session.invalidateAndCancel() }
                _ = try? await session.data(from: callback)
            }
            return true
        }
    }

    @Test func modelCallbackTravelsOnlyToItsInitiatingFlow() async throws {
        for mode in [Service.Scenario.accept, .interrupted] {
            let service = Service(mode)
            let previous = CloudConnection(method: .chatGPTSubscription, credentialRevision: 3)
            _ = try await service.subject.signIn(replacing: previous, open: service.open)
            #expect(service.delivered)
            #expect(service.revision == 3 && service.expectedID == previous.id)
            #expect(service.starts == 1 && service.opens == 1 && service.finishes == 1)
            #expect(service.queries == (mode == .interrupted ? 1 : 0))
            #expect(service.reloads == service.queries)
            #expect(service.cancellations == 0)
        }
    }

    @Test func rejectsInvalidOrUnconfirmedAttemptsWithoutRetryingTheCode() async throws {
        for (scenario, expected) in [(Service.Scenario.oldHost, SignIn.Failure.unsupported), (.denied, .denied),
                                     (.malformed, .failed), (.expired, .expired), (.uncertain, .uncertain)] {
            let service = Service(scenario)
            do {
                _ = try await service.subject.signIn(replacing: nil, open: service.open)
                Issue.record("Unexpected model sign-in")
            } catch let failure as SignIn.Failure {
                #expect(failure == expected)
            }
            await Task.yield()
            #expect(service.starts == 1 && service.revision == nil && service.expectedID == nil)
            #expect(service.finishes == (scenario == .uncertain ? 1 : 0))
            #expect(service.opens == ([.denied, .uncertain].contains(scenario) ? 1 : 0))
            #expect(service.cancellations == (scenario == .oldHost ? 0 : 1))
        }
    }

    @Test func hostCanInvalidateAnOpenBrowserFlow() async throws {
        let service = Service(.cancelled)
        do {
            _ = try await service.subject.signIn(replacing: nil, open: service.open)
            Issue.record("Invalidated login completed")
        } catch let failure as SignIn.Failure {
            #expect(failure == .cancelled)
        }
        #expect(service.queries == 1 && service.finishes == 0)
    }

    @Test func closingModalOrRevokingPairingStopsTheListener() async throws {
        for invalidation in [true, false] {
            let service = Service(.cancelled)
            let lease = ConnectionRequests(revoked: {})
            let run = Task {
                try await lease.run {
                    try await service.subject.signIn(replacing: nil) { url in service.open(url) }
                }
            }
            let deadline = ContinuousClock.now + .seconds(5)
            defer { run.cancel() }
            while service.opens == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(service.opens == 1)
            if invalidation { lease.invalidate() } else { run.cancel() }
            do {
                _ = try await run.value
                Issue.record("Unbound model session completed")
            } catch is CancellationError {}
            await Task.yield()
            #expect(service.cancellations == 1 && service.finishes == 0)
        }
    }
}
