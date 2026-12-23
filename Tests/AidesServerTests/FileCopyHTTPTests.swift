#if DEBUG
import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct FileCopyHTTPTests {
    @Test func distinguishTransportFailuresBeforeAndAfterDispatch() {
        #expect(copyFailure(ServiceTransportError.connection) == .offline)
        #expect(copyFailure(ServiceTransportError.timeout) == .timeout)
        #expect(copyFailure(ServiceTransportError.limit) == .limit)
        #expect(copyFailure(ServiceTransportError.pagination) == .unavailable)
        #expect(copyFailure(ServiceTransportError.redirect) == .denied)
        #expect(copyFailure(ServiceTransportError.connection,writing:true) == .unknown)
        #expect(copyFailure(ServiceTransportError.timeout,writing:true) == .unknown)
        #expect(copyFailure(ComponentAdapterError.conflict,writing:true) == .conflict)
    }

    @Test func onlyPairedSessionsCanReviewAndCancel() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root,grants:["list","read","transfer"])
        let plan = try await f.copyPlan()
        let token = Host.token()
        try await f.service.store.update { $0.tokenOwners[Host.digest(token)] = f.second }
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app,service:f.service)
            func send(_ body: FileCopyRequest, bearer: String) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token:bearer)
                let input = ByteBuffer(bytes:try JSONEncoder().encode(body))
                let request = Request(application:app,method:.POST,url:"/api/v1/file-copy",headers:headers,
                                      collectedBody:input,on:app.eventLoopGroup.next())
                return try await app.responder.current.respond(to:request).get()
            }
            #expect(try await send(.prepare(plan),bearer:Host.token()).status == .unauthorized)
            let result = try await send(.prepare(plan),bearer:token)
            #expect(result.status == .ok && result.headers.first(name:.cacheControl) == "no-store")
            let data = try #require(result.body.data)
            let review = try JSONDecoder().decode(FileCopyReply.self,from:data)
            let id = try #require(review.id)
            #expect(review.status == .waiting && review.review?.origin == f.second)
            let wire = String(decoding:data,as:UTF8.self)
            #expect(!wire.contains(plan.item) && !wire.contains(root.lastPathComponent) && !wire.contains(token))
            let request = FileCopyRequest.cancel(workspace:plan.source.workspace,id:id)
            let cancel = try await send(request,bearer:token)
            #expect(try JSONDecoder().decode(FileCopyReply.self,from:#require(cancel.body.data)).status == .cancelled)
            try await f.service.store.update { $0.tokenOwners.removeAll() }
            #expect(try await send(request,bearer:token).status == .unauthorized)
            #expect(try FileManager.default.contentsOfDirectory(atPath:f.output.path).isEmpty)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
#endif
