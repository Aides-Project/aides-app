import AidesCore
import Foundation

/// Prevent two concurrent approvals on this host from passing DOI preflight
/// for the same library. No automatic retries or cross-account fallbacks.
actor ZoteroWrites {
    static let shared = ZoteroWrites()
    private var busy = Set<String>()

    func perform(_ api: ZoteroAPI, event: UUID, adding: Bool) async throws -> CJ {
        let resource = api.library.resource
        guard busy.insert(resource).inserted else { throw ComponentAdapterError.conflict }
        defer { busy.remove(resource) }
        return adding ? try await api.add(event:event) : try await api.edit()
    }
}

extension ZoteroAPI {
    func checkCollection(_ id: String) async throws {
        let key = try ZoteroLibrary.key(id)
        let row = try Self.decode(await request(library.path + ["collections",key]))
        _ = try library.validate(row,expected:key,kind:"collection")
    }

    func outcome(_ item: CJ?, _ status: String, position: Int = 1, code: Int? = nil) throws -> CJ {
        var fields = try item.map { try library.metadata($0).objectValue ?? [:] } ?? [:]
        fields["position"] = .int(position)
        fields["outcome"] = .string(status)
        if let code { fields["code"] = .int(code) }
        return .object(fields)
    }

    private func article(_ suffix: String, collection: String) throws -> CJ {
        let title = try value("title" + suffix,limit:2048)
        let raw = try value("doi" + suffix)
        let author = try value("author" + suffix)
        let doi = ZoteroLibrary.doi(raw)
        guard !title.isEmpty, raw.isEmpty || doi != nil else { throw ComponentAdapterError.invalid }
        let creators: [CJ] = author.isEmpty ? [] : [.object(["creatorType":.string("author"),"name":.string(author)])]
        return .object(["itemType":.string("journalArticle"),"title":.string(title),
            "date":.string(try value("date" + suffix,limit:80)),"DOI":.string(doi ?? ""),
            "publicationTitle":.string(try value("journal" + suffix)),"creators":.array(creators),
            "collections":.array(collection.isEmpty ? [] : [.string(collection)]),
            "tags":.array([]),"relations":.object([:])])
    }

    func add(event: UUID) async throws -> CJ {
        let collection = try value("collection")
        if !collection.isEmpty { try await checkCollection(collection) }
        var drafts = [try article("",collection:collection)]
        if try ["title2","doi2","author2","date2","journal2"].contains(where:{ try !value($0,limit:2048).isEmpty }) {
            drafts.append(try article("2",collection:collection))
        }
        var seen = Set<String>(), outcomes = [Int:CJ](), pending = [(index:Int,body:CJ)]()
        for (i,draft) in drafts.enumerated() {
            if let doi = draft["DOI"]?.stringValue, !doi.isEmpty {
                guard seen.insert(doi).inserted else { throw ComponentAdapterError.invalid }
                let matches = try await lookup(doi:doi)
                guard matches.next == nil else { throw ComponentAdapterError.limit }
                if !matches.rows.isEmpty {
                    // A create approval may not silently turn into an update.
                    // Return the existing key/version for a collection-only edit.
                    let unique = matches.rows.count == 1
                    outcomes[i] = try outcome(unique ? matches.rows.first : nil,unique ? "duplicate" : "ambiguous",position:i+1)
                    continue
                }
            }
            pending.append((i,draft))
        }
        if !pending.isEmpty {
            let token = event.uuidString.replacingOccurrences(of:"-",with:"").lowercased()
            let response: ServiceResponse
            do {
                response = try await request(library.path + ["items"],command:.postBatch(pending.map(\.body)),
                                             headers:["Zotero-Write-Token":token])
            } catch ComponentAdapterError.conflict {
                // A reused write token can also return 412. Report current DOI
                // matches as evidence, never infer success or replay the POST.
                for item in pending {
                    let doi = ZoteroLibrary.doi(item.body["DOI"]?.text ?? "")
                    let current: CJ?
                    if let doi {
                        let matches = try await lookup(doi:doi)
                        current = matches.next == nil && matches.rows.count == 1 ? matches.rows.first : nil
                    } else { current = nil }
                    outcomes[item.index] = try outcome(current,"conflict",position:item.index+1)
                }
                return result(outcomes.keys.sorted().compactMap { outcomes[$0] },status:"conflict")
            }
            let receipt = try Self.decode(response)
            var ids = Set<String>()
            for (n,item) in pending.enumerated() {
                let index = String(n), position = item.index + 1
                let failure = receipt["failed"]?[index]
                let success = receipt["successful"]?[index]?["key"] ?? receipt["success"]?[index]
                guard receipt["unchanged"]?[index] == nil, (failure == nil) != (success == nil)
                else { throw ComponentAdapterError.unknown }
                if let failure {
                    guard let code = failure["code"]?.intValue, (400...599).contains(code)
                    else { throw ComponentAdapterError.unknown }
                    outcomes[item.index] = try outcome(nil,"failed",position:position,code:code)
                    continue
                }
                let key = try ZoteroLibrary.key(success?.stringValue)
                guard ids.insert(key).inserted else { throw ComponentAdapterError.unknown }
                do {
                    let saved = try library.validate(await fetch(key),expected:key)
                    guard saved["title"] == item.body["title"], saved["itemType"] == item.body["itemType"],
                          saved["DOI"]?.text ?? "" == item.body["DOI"]?.text,
                          saved["date"]?.text ?? "" == item.body["date"]?.text,
                          saved["publicationTitle"]?.text ?? "" == item.body["publicationTitle"]?.text,
                          saved["creators"] == item.body["creators"], saved["collections"] == item.body["collections"]
                    else { throw ComponentAdapterError.unknown }
                    outcomes[item.index] = try outcome(saved,"created",position:position)
                } catch {
                    try Task.checkCancellation()
                    guard pending.count > 1 else { throw ComponentAdapterError.unknown }
                    // Preserve successful siblings even if another readback is
                    // unavailable. Its key is evidence for manual reconciliation.
                    outcomes[item.index] = .object(["position":.int(position),"outcome":.string("unknown"),
                        "id":.string(key),"link":.string(library.source(key))])
                }
            }
        }
        let rows = outcomes.keys.sorted().compactMap { outcomes[$0] }
        return result(rows,status:rows.allSatisfy { $0["outcome"] == .string("created") } ? "created" :
                        rows.count == 1 ? rows.first?["outcome"]?.text : "partial")
    }

    func changes(_ data: CJ) async throws -> [String:CJ] {
        var patch = [String:CJ]()
        for (name,field) in [("title","title"),("date","date"),("journal","publicationTitle")] {
            let replacement = try value(name,limit:name == "title" ? 2048 : 512)
            if !replacement.isEmpty, data[field] != .string(replacement) {
                guard data[field]?.stringValue != nil else { throw ComponentAdapterError.invalid }
                patch[field] = .string(replacement)
            }
        }
        let collection = try value("collection"), tag = try value("tag"), mode = try value("mode")
        guard ["add","remove",""].contains(mode) else { throw ComponentAdapterError.invalid }
        if !collection.isEmpty {
            try await checkCollection(collection)
            guard let old = data["collections"]?.arrayValue else { throw ComponentAdapterError.invalid }
            let names = try old.map { try ZoteroLibrary.key($0.stringValue) }
            let new = mode == "remove" ? names.filter { $0 != collection } :
                names.contains(collection) ? names : names + [collection]
            if new != names { patch["collections"] = .array(new.map(CJ.string)) }
        }
        if !tag.isEmpty {
            guard let old = data["tags"]?.arrayValue, old.allSatisfy({ $0["tag"]?.stringValue != nil })
            else { throw ComponentAdapterError.invalid }
            let exists = old.contains { $0["tag"] == .string(tag) }
            let new = mode == "remove" ? old.filter { $0["tag"] != .string(tag) } :
                exists ? old : old + [.object(["tag":.string(tag)])]
            if new != old { patch["tags"] = .array(new) }
        }
        return patch
    }

    func edit() async throws -> CJ {
        let id = try ZoteroLibrary.key(input["id"]?.stringValue)
        let version = try value("version")
        let draft = SyncDraft(id:id,baseVersion:version,content:input)
        let current: CJ
        do { current = try library.validate(await fetch(id),expected:id) }
        catch ComponentAdapterError.unavailable { return result([try outcome(nil,"missing")],status:"conflict") }
        let remote = try library.metadata(current)
        let comparison = try draft.compare(remote:remote,version:remote["version"]?.stringValue)
        if comparison.conflict { return result([try outcome(current,"conflict")],status:"conflict") }
        let patch = try await changes(current)
        if patch.isEmpty { return result([try outcome(current,"unchanged")],status:"unchanged") }
        do {
            let response = try await request(library.path + ["items",id],command:.patch(.object(patch)),
                                              headers:["If-Unmodified-Since-Version":comparison.requireUnchanged()])
            guard response.status == 204 else { throw ComponentAdapterError.unknown }
        } catch ComponentAdapterError.conflict {
            let fresh: CJ?
            do { fresh = try library.validate(await fetch(id),expected:id) }
            catch ComponentAdapterError.unavailable { fresh = nil }
            return result([try outcome(fresh,fresh == nil ? "missing" : "conflict")],status:"conflict")
        }
        let saved = try library.validate(await fetch(id),expected:id)
        guard let revision = saved["version"]?.intValue, revision > (current["version"]?.intValue ?? 0),
              patch.allSatisfy({ saved[$0.key] == $0.value }) else { throw ComponentAdapterError.unknown }
        return result([try outcome(saved,"updated")],status:"updated")
    }
}
