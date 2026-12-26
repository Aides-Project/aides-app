import AidesCore
import Foundation

/// Eligibility belongs to the adapter. These are the only two HTTP bodies
/// accepted even when the adapter has permission. Never accept GraphQL text.
enum AniListRead {
    static let headers = ["accept": "application/json", "content-type": "application/json"]
    private static let fields = "id type isAdult genres title { romaji english native } season seasonYear startDate { year month day } format status episodes source siteUrl"
    private static let search = """
    query Anime($keyword: String!, $page: Int!, $perPage: Int!) {
      Page(page: $page, perPage: $perPage) {
        pageInfo { currentPage hasNextPage perPage }
        media(search: $keyword, type: ANIME, isAdult: false) { \(fields) }
      }
    }
    """
    private static let detail = """
    query AnimeByID($id: Int!) {
      Media(id: $id, type: ANIME, isAdult: false) { \(fields) }
    }
    """

    static func plan(_ command: ServiceCommand) throws -> ServicePlan {
        let query: String, variables: CJ
        switch command {
        case .aniListSearch(let keyword, let page, let count):
            guard (1...200).contains(keyword.utf8.count), !keyword.trimmingCharacters(in: .whitespaces).isEmpty,
                  keyword.rangeOfCharacter(from: .controlCharacters) == nil, (1...20).contains(page),
                  (1...25).contains(count) else { throw ComponentAdapterError.denied }
            query = search
            variables = .object(["keyword": .string(keyword), "page": .int(page), "perPage": .int(count)])
        case .aniListMedia(let id):
            guard (1...2_147_483_647).contains(id) else { throw ComponentAdapterError.denied }
            query = detail
            variables = .object(["id": .int(id)])
        default: throw ComponentAdapterError.denied
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = try encoder.encode(CJ.object(["query": .string(query), "variables": variables]))
        return ServicePlan(method: "POST", headers: headers, body: body, mutating: false)
    }

    static func accepts(_ body: Data) -> Bool {
        guard body.count <= 4096, let value = try? JSONDecoder().decode(CJ.self, from: body),
              let vars = value["variables"] else { return false }
        let command: ServiceCommand
        if let id = vars["id"]?.intValue {
            command = .aniListMedia(id: id)
        } else if let keyword = vars["keyword"]?.stringValue, let page = vars["page"]?.intValue,
                  let count = vars["perPage"]?.intValue {
            command = .aniListSearch(keyword: keyword, page: page, perPage: count)
        } else { return false }
        // Byte equality also rejects duplicate keys, extra documents and
        // number spellings that a JSON decoder could round to an integer.
        return (try? plan(command).body) == body
    }
}
