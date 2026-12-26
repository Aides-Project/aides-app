import AidesCore
import Foundation

extension RaindropClient {
    /// The provider documents no atomic If-Match for a bookmark. Compare
    /// immediately before a single-field update, then verify by a fresh GET.
    func change(_ operation: String, input: CJ, collection: Int) async throws -> CJ {
        let destination: Int
        let id: Int?
        let expectedTitle: String, expectedLink: String, expectedTags: [String]
        let command: ServiceCommand
        switch operation {
        case "save":
            destination = collection
            id = nil
            expectedLink = try RaindropValues.link(input.field("link"),saving:true)
            expectedTitle = try RaindropValues.singleLine(input.field("title"),limit:256)
            expectedTags = try RaindropValues.tags(input["tags"]?.stringValue ?? "")
            command = .post(.object(["link":.string(expectedLink),"title":.string(expectedTitle),
                                     "collection":.object(["$id":.int(collection)]),
                                     "tags":.array(expectedTags.map(CJ.string))]))
            _ = try await collectionName(collection)
        case "move","retag":
            let replacements: [String]?
            if operation == "move" {
                destination = try RaindropValues.identifier(input["destination"]?.stringValue)
                guard destination != collection else { throw ComponentAdapterError.denied }
                replacements = nil
                command = .replace(.object(["collection":.object(["$id":.int(destination)])]))
                _ = try await collectionName(destination)
            } else {
                destination = collection
                guard let tags = input["tags"]?.stringValue else { throw ComponentAdapterError.invalid }
                let values = try RaindropValues.tags(tags)
                replacements = values
                command = .replace(.object(["tags":.array(values.map(CJ.string))]))
            }
            _ = try await collectionName(collection)
            let (observed,_) = try await current(input,collection:collection)
            id = observed.id
            expectedLink = observed.link
            expectedTitle = observed.title
            expectedTags = replacements ?? observed.tags
        default: throw ComponentAdapterError.denied
        }
        let path = id.map { ["raindrop",String($0)] } ?? ["raindrop"]
        let ack = try await request(command,path)
        guard let saved = ack["item"]?["_id"]?.intValue, (1...9_007_199_254_740_991).contains(saved),
              id == nil || id == saved else { throw ComponentAdapterError.unknown }
        do {
            let (after,_) = try await bookmark(saved,collection:destination)
            guard after.link.utf8.elementsEqual(expectedLink.utf8), after.title == expectedTitle,
                  after.tags.sorted() == expectedTags.sorted() else { throw ComponentAdapterError.unknown }
            return .object(["items":.array([after.projection])])
        } catch {
            // A rejected, stale, interrupted or malformed readback cannot
            // establish that the provider rejected the preceding write.
            throw ComponentAdapterError.unknown
        }
    }
}
