import AidesCore
import Foundation

/// Collect a single page of document summaries. Never fetch an abstract, a
/// provider-supplied URL or a query history token. Preserve ESearch ordering.
struct PubMed: Sendable {
    let contact: String?
    let read: @Sendable (String, [URLQueryItem], Int) async throws -> ServiceResponse
    enum Failure: Error { case rateLimited, unavailable }
    static let invalid = ComponentAdapterError.invalid

    func search(_ input: CJ, compact: Bool = false) async throws -> CJ {
        guard let fields = input.objectValue, Set(fields.keys).isSubset(of: ["query", "offset"]),
              fields.values.allSatisfy({ $0.stringValue != nil }),
              let query = fields["query"]?.stringValue, query.utf8.count <= 1_280,
              query.unicodeScalars.count <= 320, query.rangeOfCharacter(from: .controlCharacters) == nil,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Self.invalid }
        let raw = fields["offset"]?.stringValue ?? ""
        guard raw.wholeMatch(of: /[0-9]{0,4}/) != nil, let offset = Int(raw.isEmpty ? "0" : raw)
        else { throw Self.invalid }

        func stopped(_ status: String) -> CJ { .object(["status": .string(status), "papers": .array([])]) }
        guard let contact, contact.utf8.count <= 190, !contact.contains(".."),
              contact.wholeMatch(of: /[A-Za-z0-9_+-][A-Za-z0-9_.+-]*@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/) != nil,
              !contact.lowercased().contains("@example."),
              ![".test", ".invalid", ".example", ".localhost"].contains(where: contact.lowercased().hasSuffix)
        else { return stopped("contactRequired") }

        let common = ["tool": "AidesResearch", "email": contact, "db": "pubmed", "retmode": "json"]
        func fetch(_ name: String, _ extra: [String:String], limit: Int) async throws -> CJ {
            let params = common.merging(extra) { first, _ in first }
            let query = params.keys.sorted().map { URLQueryItem(name: $0, value: params[$0]) }
            try Task.checkCancellation()
            let response = try await read(name, query, limit)
            try Task.checkCancellation()
            switch response.status {
            case 429, 503: throw Failure.rateLimited
            case 401, 403: throw ComponentAdapterError.denied
            case 200: break
            default: throw Failure.unavailable
            }
            guard response.body.count <= limit,
                  response.headers["content-type"]?.split(separator: ";").first?.lowercased() == "application/json",
                  let document = try? ComponentJSONDocument.decode(response.body, path: name, maxDepth: 16)
            else { throw Self.invalid }
            guard document["error"] == nil, document["ERROR"] == nil else { throw Failure.unavailable }
            return document
        }

        do {
            let size = min(5, 10_000 - offset)
            let page = try await fetch("esearch.fcgi", ["term": query, "retstart": String(offset),
                "retmax": String(size), "sort": "relevance"], limit: 128 << 10)
            guard let search = page["esearchresult"], search["ERROR"] == nil,
                  let count = search["count"]?.stringValue, count.wholeMatch(of: /[0-9]{1,12}/) != nil,
                  let total = Int(count), search["retstart"]?.stringValue == String(offset),
                  let rows = search["idlist"]?.arrayValue, rows.count <= min(size, max(0, total - offset))
            else { throw Self.invalid }
            let ids = rows.compactMap(\.stringValue)
            guard ids.count == rows.count, Set(ids).count == ids.count,
                  ids.allSatisfy({ $0.wholeMatch(of: /[1-9][0-9]{0,9}/) != nil }) else { throw Self.invalid }
            var result: [String:CJ] = ["total": .string(count)]
            var papers = [CJ](), missing = [String]()
            var partial = rows.count < min(size, max(0, total - offset)) || search["errorlist"] != nil ||
                search["warninglist"]?["phrasesignored"]?.arrayValue?.isEmpty == false || total > 10_000
            if !ids.isEmpty {
                let batch = try await fetch("esummary.fcgi", ["id": ids.joined(separator: ",")], limit: 1 << 20)
                guard let summaries = batch["result"], let keys = summaries["uids"]?.arrayValue else { throw Self.invalid }
                let returned = Set(keys.compactMap(\.stringValue))
                guard returned.count == keys.count, returned.isSubset(of: ids) else { throw Self.invalid }
                for id in ids {
                    guard returned.contains(id), let value = summaries[id], value["error"] == nil,
                          let paper = try Self.project(value, id: id, compact: compact, partial: &partial)
                    else { missing.append(id); continue }
                    papers.append(paper)
                }
                let next = offset + ids.count
                if next < min(total, 10_000) { result["next"] = .string(String(next)) }
            }
            if !missing.isEmpty {
                result["missing"] = .string(missing.joined(separator: ", "))
                partial = true
            }
            result["status"] = .string(partial ? "partial" : papers.isEmpty ? "empty" : "ok")
            result["papers"] = .array(papers)
            result["fetched"] = .string(Date.now.ISO8601Format())
            let output = CJ.object(result)
            guard try JSONEncoder.sortedComponent(output).count <= (compact ? 8_192 : 32_768)
            else { throw ComponentAdapterError.limit }
            return output
        } catch Failure.rateLimited {
            return stopped("rateLimited")
        } catch Failure.unavailable {
            return stopped("unavailable")
        } catch let error as ServiceTransportError where error == .connection || error == .timeout {
            return stopped("unavailable")
        }
    }

    static func project(_ row: CJ, id: String, compact: Bool, partial: inout Bool) throws -> CJ? {
        guard row["uid"]?.stringValue == id else { throw invalid }
        func clean(_ source: String?, _ limit: Int) -> String? {
            guard let source else { return nil }
            let value = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !value.isEmpty, value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            if value.utf8.count <= limit { return value }
            partial = true
            var shortened = value.utf8.prefix(limit - 3)
            while !shortened.isEmpty, String(bytes: shortened, encoding: .utf8) == nil { shortened = shortened.dropLast() }
            return String(decoding: shortened, as: UTF8.self) + "…"
        }
        guard let title = clean(row["title"]?.stringValue, compact ? 340 : 640) else { return nil }
        let link = "https://pubmed.ncbi.nlm.nih.gov/" + id + "/"
        var item: [String:CJ] = ["id": .string(id), "provider": .string("PubMed"),
                                "title": .string(title), "url": .string(link)]
        let names = row["authors"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
        if let authors = clean(names.joined(separator: ", "), compact ? 120 : 280) { item["authors"] = .string(authors) }
        if let journal = clean(row["fulljournalname"]?.stringValue ?? row["source"]?.stringValue,
                               compact ? 90 : 180) { item["journal"] = .string(journal) }
        if let date = clean(row["pubdate"]?.stringValue, 80) { item["published"] = .string(date) }
        let types = row["pubtype"]?.arrayValue?.compactMap { $0.stringValue?.lowercased() } ?? []
        // A retraction notice ("Retraction of Publication") is not itself the retracted work.
        if types.contains("retracted publication") { item["retracted"] = .bool(true) }
        let identifiers = row["articleids"]?.arrayValue ?? []
        let dois = Set(identifiers.filter { $0["idtype"] == .string("doi") }.compactMap {
            $0["value"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        if dois.count == 1, let doi = dois.first,
           doi.wholeMatch(of: /10\.[0-9]{4,9}\/[a-z0-9._;()\/-]{1,200}/) != nil,
           !doi.split(separator: "/", omittingEmptySubsequences: false).contains(where: { ["", ".", ".."].contains($0) }) {
            item["doi"] = .string(doi)
        } else if !dois.isEmpty { partial = true }

        if !compact {
            let data = try JSONEncoder.sortedComponent(.object(item))
            item["record"] = .string(String(decoding: data, as: UTF8.self))
            let parts = ["authors", "title", "journal", "published"].compactMap { item[$0]?.stringValue }
            let source = item["doi"]?.stringValue.map { "https://doi.org/" + $0 }
            if let source { item["article"] = .string(source) }
            item["citation"] = .string((parts + ["PMID " + id, source ?? link]).joined(separator: ". "))
        }
        if let date = clean(row["daterevised"]?.stringValue, 80) { item["updated"] = .string(date) }
        return .object(item)
    }
}
