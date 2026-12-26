import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN06WireTests {
    @Test func statusAndPayload() throws {
        func value(_ status: Int, _ body: String = "", empty: Bool = false) throws -> CJ {
            try TodoistBackoff.decode(.init(status:status,headers:["content-type":"application/json","retry-after":"9"],
                                            body:Data(body.utf8)),emptyAllowed:empty)
        }
        for code in [401,403] {
            #expect(throws: ComponentAdapterError.denied) { try value(code) }
        }
        #expect(throws: TodoistThrottle(seconds:9)) { try value(429) }
        #expect(throws: ComponentAdapterError.failed) { try value(500) }
        #expect(throws: ComponentAdapterError.unavailable) { try value(503) }
        #expect(throws: ComponentAdapterError.invalid) { try value(202,"{}") }
        #expect(throws: ComponentAdapterError.invalid) { try value(204) }
        #expect(try value(204,empty:true) == .null)
        for body in ["[]","{",#"{"error":"forbidden"}"#,#"{"error_code":477}"#] {
            #expect(throws: ComponentAdapterError.invalid) { try value(200,body) }
        }
        #expect(try value(201,#"{"id":"created"}"#) == .object(["id":.string("created")]))
    }

    @Test func throttleIsGenerationScopedAndCancellationWins() async throws {
        let limiter = TodoistBackoff(), generation = UUID(), now = ContinuousClock.now
        await limiter.delay(generation,seconds:10,now:now)
        await limiter.delay(generation,seconds:1,now:now)
        try await limiter.check(UUID(),now:now)
        await #expect(throws: TodoistThrottle(seconds:9)) {
            try await limiter.check(generation,now:now + .seconds(1))
        }
        try await limiter.check(generation,now:now + .seconds(10))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await limiter.check(generation)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }
}
