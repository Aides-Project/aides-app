import Foundation
import Security

/// Only native, user-edited fields. No generic form, service response, mention
/// list, approval, preview ticket or connection data can be serialized here.
struct MastoDraft: Equatable {
    var body, visibility, language, warning, authorship: String

    fileprivate var fields: [String] { [body, visibility, language, warning, authorship] }

    fileprivate func validate() throws {
        guard body.utf8.count <= 16_384, warning.utf8.count <= 4_096,
              !body.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              ["public","unlisted","private","direct"].contains(visibility),
              ["self","assisted"].contains(authorship),
              language.wholeMatch(of:/[a-z]{2}/) != nil,
              Locale.LanguageCode.isoLanguageCodes.contains(Locale.LanguageCode(language)),
              !body.utf8.contains(0), !warning.utf8.contains(0)
        else { throw MastoDraftError.invalid }
        // An unfinished draft may still need recipients or #AI. Only the host
        // can validate the completed draft against the current instance.
    }
}

enum MastoDraftError: Error { case invalid, unavailable, denied }

@MainActor
protocol MastoDraftStorage {
    func names(_ service: String) throws -> Set<String>
    func read(_ service: String, _ name: String) throws -> Data?
    func write(_ service: String, _ name: String, _ value: Data) throws
    func delete(_ service: String, _ name: String) throws
}

/// A failed Keychain operation never falls back to disk or preferences.
struct MastoDraftKeychain: MastoDraftStorage {
    private func query(_ service: String, _ name: String? = nil) -> [String:Any] {
        var item: [String:Any] = [
            kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:service,
            kSecUseDataProtectionKeychain as String:true, kSecAttrSynchronizable as String:false
        ]
        if let name { item[kSecAttrAccount as String] = name }
        return item
    }

    func names(_ service: String) throws -> Set<String> {
        var item = query(service)
        item[kSecMatchLimit as String] = kSecMatchLimitAll
        item[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = result as? [[String:Any]] else { throw MastoDraftError.unavailable }
        return Set(rows.compactMap { $0[kSecAttrAccount as String] as? String })
    }

    func read(_ service: String, _ name: String) throws -> Data? {
        var item = query(service,name)
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw MastoDraftError.unavailable }
        return data
    }

    func write(_ service: String, _ name: String, _ value: Data) throws {
        var item = query(service,name)
        let update = [kSecValueData as String:value]
        var status = SecItemUpdate(item as CFDictionary,update as CFDictionary)
        if status == errSecItemNotFound {
            item[kSecValueData as String] = value
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary,nil)
        }
        guard status == errSecSuccess else { throw MastoDraftError.unavailable }
    }

    func delete(_ service: String, _ name: String) throws {
        let status = SecItemDelete(query(service,name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw MastoDraftError.unavailable }
    }
}

/// The manifest is the only commit point. Write bounded Keychain values so a
/// large draft or interrupted replacement never overwrites the previous body.
@MainActor
struct MastoDraftVault {
    let store: any MastoDraftStorage
    let service: String
    let slot: String

    private struct Manifest: Codable {
        let id: UUID
        let chunks: Int
    }
    private static let size = 3_072

    private func names(_ manifest: Manifest) -> [String] {
        (0..<manifest.chunks).map { slot + "." + manifest.id.uuidString + "." + String($0) }
    }

    private func committed() throws -> [String] {
        guard let data = try store.read(service, slot) else { return [] }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from:data),
              (1...16).contains(manifest.chunks) else { throw MastoDraftError.invalid }
        return names(manifest)
    }

    func count() throws -> Int {
        let keys = try committed()
        guard !keys.isEmpty else { return 0 }
        guard try store.names(service).isSuperset(of:keys) else { throw MastoDraftError.unavailable }
        return 1
    }

    func load() throws -> MastoDraft? {
        let keys = try committed()
        guard !keys.isEmpty else { return nil }
        var data = Data()
        for key in keys {
            guard let piece = try store.read(service,key), (1...Self.size).contains(piece.count)
            else { throw MastoDraftError.unavailable }
            data.append(piece)
        }
        guard let fields = try? PropertyListDecoder().decode([String].self,from:data),
              fields.count == 5 else { throw MastoDraftError.invalid }
        let draft = MastoDraft(body:fields[0],visibility:fields[1],language:fields[2],warning:fields[3],authorship:fields[4])
        try draft.validate()
        return draft
    }

    func save(_ draft: MastoDraft) throws {
        try draft.validate()
        let data = try PropertyListEncoder().encode(draft.fields)
        let manifest = Manifest(id:UUID(), chunks:(data.count + Self.size - 1) / Self.size)
        guard (1...16).contains(manifest.chunks) else { throw MastoDraftError.invalid }
        let keys = names(manifest)
        do {
            for (index,key) in keys.enumerated() {
                let start = index * Self.size
                try store.write(service,key,data.subdata(in:start..<min(data.count,start + Self.size)))
            }
            try store.write(service,slot,JSONEncoder().encode(manifest))
        } catch {
            for key in keys { try? store.delete(service,key) }
            throw MastoDraftError.unavailable
        }
        // Retry orphan cleanup during the next complete catalog refresh.
        try? prune()
    }

    func prune() throws {
        let keep = try Set(committed())
        for key in try store.names(service) where key.hasPrefix(slot + ".") && !keep.contains(key) {
            try store.delete(service,key)
        }
    }

    func discard(ifMatching expected: MastoDraft? = nil) throws {
        if let expected {
            guard let saved = try load(),
                  zip(expected.fields,saved.fields).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else { return }
        }
        try store.delete(service,slot)
        try prune()
    }
}
