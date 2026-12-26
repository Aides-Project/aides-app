import Foundation
import Vapor

func configurePrivateHTTP(_ app: Application) {
    // Vapor's decoder traces the entire HTTP head and body before routing.
    // Even LOG_LEVEL=trace must not expose a pairing token or a private reply.
    app.logger.logLevel = max(.info, app.logger.logLevel)
    app.http.server.configuration.logger.logLevel = max(.info, app.http.server.configuration.logger.logLevel)

    // Both Vapor defaults include request data, even for an unmatched path.
    // Retain any other middleware, including the isolated OAuth issuer.
    var middleware = Middlewares()
    middleware.use(PrivateHTTP())
    for item in app.middleware.resolve() where !(item is RouteLoggingMiddleware || item is ErrorMiddleware) {
        middleware.use(item)
    }
    app.middleware = middleware
}

private struct PrivateHTTP: Middleware {
    private static let silent = Logger(label: "aides.request", factory: SwiftLogNoOpLogHandler.init)

    func respond(to request: Request, chainingTo next: Responder) -> EventLoopFuture<Response> {
        // Request.logger carries the caller-controlled X-Request-Id.
        request.logger = Self.silent
        let logger = request.application.logger
        return next.respond(to: request).recover { error in
            Self.failure(error)
        }.map { response in
            let code = response.status.code
            logger.log(level: code >= 500 ? .error : code >= 400 ? .warning : .info,
                       "HTTP response \(code)")
            return response
        }
    }

    private struct Failure: Encodable {
        let error = true
        let reason: String
    }

    private static func failure(_ error: Error) -> Response {
        let abort = error as? AbortError
        let status = abort?.status ?? .internalServerError
        var headers = abort?.headers ?? [:]
        headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        headers.replaceOrAdd(name: .contentType, value: "application/json; charset=utf-8")
        // Only explicit application Abort messages are for the client. In
        // particular, a DecodingError may contain the submitted data itself.
        let reason = (error as? Abort)?.reason ?? status.reasonPhrase
        let body = (try? JSONEncoder().encode(Failure(reason: reason)))
            ?? Data(#"{"error":true,"reason":"Request failed."}"#.utf8)
        return Response(status: status, headers: headers, body: .init(data: body))
    }
}
