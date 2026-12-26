import AidesCore
import Foundation

extension MastodonAPI {
    func publish(actor: String, reviews: MastodonReviews = .shared,
                 beforeWrite: @Sendable () async throws -> Void) async throws -> CJ {
        let draft = try MastodonDraft(access.input)
        let instance = try Self.decode(await send(.get, ["api", "v2", "instance"], [], [:]))
        let preview = try MastodonPreview(draft, access: access, actor: actor, instance: instance)
        if access.operation == "preview" {
            return access.output([preview.item(try await reviews.create(preview))])
        }
        guard access.operation == "post", access.input["mentions"] == .string(draft.mentions),
              let review = access.input["review"]?.stringValue, let key = UUID(uuidString: review),
              key.uuidString == review else { throw ComponentAdapterError.conflict }
        try await beforeWrite()
        try await reviews.consume(review, preview: preview)
        // A lost reply is not proof of failure. The preview cannot be re-used,
        // including beyond the instance's one-hour deduplication window.
        let row: CJ
        do {
            row = try Self.decode(await send(.post(draft.payload), Self.statuses, [], ["Idempotency-Key": review]))
        } catch let known as MastodonRate { throw known }
        catch let failure as ComponentAdapterError where [.denied, .conflict].contains(failure) { throw failure }
        catch { throw ComponentAdapterError.unknown }

        guard let id = row["id"]?.stringValue, MastodonAccess.numeric(id),
              row["account"]?["id"] == .string(access.owner), row["account"]?["acct"] == .string(actor),
              row["visibility"] == .string(draft.visibility), row["language"] == .string(draft.language),
              row["spoiler_text"] == .string(draft.warning), draft.validRecipients(row, host: access.site.endpoint.host),
              let html = row["content"]?.stringValue, !html.isEmpty,
              let link = row["url"]?.stringValue,
              link == "https://" + access.site.endpoint.host + "/@" + actor + "/" + id else {
            throw ComponentAdapterError.unknown
        }

        var readback = "notAuthorized"
        if access.canRead {
            let response: ServiceResponse?
            do { response = try await send(.get, Self.statuses + [id], [], [:]) }
            catch let failure as ServiceTransportError where [.timeout, .connection].contains(failure) { response = nil }
            catch let rate as MastodonRate {
                await MastodonCooldown.shared.delay(access.identity, seconds: rate.seconds)
                response = nil
            }
            if let response, response.status == 200 {
                let checked = try Self.decode(response)
                guard ["id", "url", "visibility", "language", "spoiler_text", "content"].allSatisfy({
                    checked[$0] == row[$0]
                }), checked["account"]?["id"] == .string(access.owner),
                draft.validRecipients(checked, host: access.site.endpoint.host) else { throw ComponentAdapterError.unknown }
                readback = "verified"
            } else {
                if let response, [401, 403].contains(response.status) { throw ComponentAdapterError.denied }
                readback = "unavailable"
            }
        }
        return access.output([.object(["id": .string(id), "title": .string(preview.author),
            "link": .string(link), "visibility": .string(draft.visibility), "readback": .string(readback)])])
    }
}
