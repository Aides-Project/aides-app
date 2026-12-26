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
            row = try Self.decode(await send(.post(preview.payload), Self.statuses, [], ["Idempotency-Key": review]))
        } catch let known as MastodonRate { throw known }
        catch let failure as ComponentAdapterError where [.denied, .conflict].contains(failure) { throw failure }
        catch { throw ComponentAdapterError.unknown }

        guard let id = row["id"]?.stringValue, MastodonAccess.numeric(id),
              row["account"]?["id"] == .string(access.owner), row["account"]?["acct"] == .string(actor),
              row["visibility"] == .string(draft.visibility), row["language"] == .string(draft.language),
              row["spoiler_text"] == .string(draft.warning), draft.validRecipients(row, host: access.site.endpoint.host),
              preview.permitsQuotePolicy(row), let html = row["content"]?.stringValue, !html.isEmpty,
              let link = row["url"]?.stringValue,
              link == "https://" + access.site.endpoint.host + "/@" + actor + "/" + id else {
            throw ComponentAdapterError.unknown
        }

        let readback = try await verifyPublished(id: id, row: row, preview: preview)
        return access.output([.object(["id": .string(id), "title": .string(preview.author),
            "link": .string(link), "visibility": .string(draft.visibility), "readback": .string(readback)])])
    }

    private func verifyPublished(id: String, row: CJ, preview: MastodonPreview) async throws -> String {
        let draft = preview.draft
        guard access.canRead else { return "notAuthorized" }
        let path = Self.statuses + [id]
        guard let checked = try await readPublished(path) else { return "unavailable" }
        guard ["id", "url", "visibility", "language", "spoiler_text", "content", "sensitive"].allSatisfy({
            checked[$0] == row[$0]
        }), checked["account"]?["id"] == .string(access.owner),
        preview.permitsQuotePolicy(checked), draft.validRecipients(checked, host: access.site.endpoint.host)
        else { throw ComponentAdapterError.unknown }

        // Two identical HTML renderings do not establish that the approved
        // text was stored. Only read this author's own source, never parse
        // rendered links, hashtags or mentions back into a possible draft.
        guard let source = try await readPublished(path + ["source"]) else { return "unavailable" }
        guard source["id"] == .string(id), source["text"] == .string(draft.body),
              source["spoiler_text"] == .string(draft.warning) else { throw ComponentAdapterError.unknown }
        return "verified"
    }

    private func readPublished(_ path: [String]) async throws -> CJ? {
        do {
            let response = try await send(.get, path, [], [:])
            if [401, 403].contains(response.status) { throw ComponentAdapterError.denied }
            guard response.status == 200 else { return nil }
            return try Self.decode(response)
        } catch let failure as ServiceTransportError where [.timeout, .connection].contains(failure) {
            return nil
        } catch let rate as MastodonRate {
            await MastodonCooldown.shared.delay(access.identity, seconds: rate.seconds)
            return nil
        }
    }
}
