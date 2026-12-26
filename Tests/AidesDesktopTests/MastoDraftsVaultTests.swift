import Foundation
import Testing
@testable import AidesDesktop

/// Isolated across tests. No real Keychain, service, account or device data.
@MainActor
final class DraftMemoryKeys: MastoDraftStorage {
    var rows = [String:[String:Data]]()
    var reads = [String]()
    var reject: String?
    var locked = false

    func names(_ service: String) throws -> Set<String> {
        guard !locked else { throw MastoDraftError.unavailable }
        return Set(rows[service,default:[:]].keys)
    }
    func read(_ service: String, _ name: String) throws -> Data? {
        guard !locked else { throw MastoDraftError.unavailable }
        reads.append(name)
        return rows[service]?[name]
    }
    func write(_ service: String, _ name: String, _ value: Data) throws {
        guard !locked, name != reject else { throw MastoDraftError.unavailable }
        rows[service,default:[:]][name] = value
    }
    func delete(_ service: String, _ name: String) throws {
        guard !locked else { throw MastoDraftError.unavailable }
        rows[service]?[name] = nil
    }
}

@MainActor
struct MastoDraftsVaultTests {
    let sample = MastoDraft(body:"本人撰写 🧑‍💻",visibility:"private",language:"zh",warning:"剧透",authorship:"self")

    @Test func interruptedOverwriteRestartAndMetadataOnlyCount() throws {
        let keys = DraftMemoryKeys()
        let vault = MastoDraftVault(store:keys,service:"area",slot:"grant")
        #expect(try vault.count() == 0)
        try vault.save(sample)
        var replacement = sample
        replacement.body = String(repeating:"🟡",count:4_096)
        replacement.warning = String(repeating:"🌍",count:1_024)
        keys.reject = "grant"
        let original = keys.rows
        #expect(throws:MastoDraftError.unavailable) { try vault.save(replacement) }
        #expect(keys.rows == original)
        let restarted = MastoDraftVault(store:keys,service:"area",slot:"grant")
        #expect(try restarted.load() == sample)
        keys.reject = nil
        try restarted.save(replacement)
        #expect(keys.rows["area"]?.values.allSatisfy { $0.count <= 3_072 } == true)
        keys.reads = []
        #expect(try restarted.count() == 1)
        #expect(keys.reads == ["grant"])
        #expect(try restarted.load() == replacement)
        try restarted.discard(ifMatching:sample)
        #expect(try restarted.load() == replacement)
        try restarted.discard(ifMatching:replacement)
        #expect(try restarted.count() == 0)
        #expect(keys.rows["area"]?.isEmpty == true)
    }

    @Test func invalidInputsLockedStorePartialWritesAndCorruption() throws {
        let keys = DraftMemoryKeys()
        let vault = MastoDraftVault(store:keys,service:"area",slot:"grant")
        for (field,value) in [(\MastoDraft.body," "), (\.warning,String(repeating:"a",count:4_097)),
                              (\.body,String(repeating:"a",count:16_385)), (\.authorship,"remote"),
                              (\.visibility,"default"), (\.language,"bogus")] {
            var draft = sample
            draft[keyPath:field] = value
            #expect(throws:MastoDraftError.invalid) { try vault.save(draft) }
        }
        #expect(keys.rows.isEmpty)
        try vault.save(sample)
        keys.locked = true
        #expect(throws:MastoDraftError.unavailable) { _ = try vault.count() }
        #expect(throws:MastoDraftError.unavailable) { _ = try vault.load() }
        keys.locked = false
        keys.rows["area"]?["grant.orphan"] = Data([0])
        try vault.prune()
        #expect(keys.rows["area"]?["grant.orphan"] == nil)
        let key = try #require(keys.rows["area"]?.keys.first(where: { $0 != "grant" }))
        keys.rows["area"]?[key] = nil
        #expect(throws:MastoDraftError.unavailable) { _ = try vault.count() }
        #expect(throws:MastoDraftError.unavailable) { _ = try vault.load() }
        keys.rows["area"]?["grant"] = Data([0])
        #expect(throws:MastoDraftError.invalid) { _ = try vault.count() }
        try vault.discard()
        #expect(try vault.load() == nil)
    }
}
