import CryptoKit
import Darwin
import Foundation

/// Only the authenticated ciphertext is part of the SQLite transaction.
/// Never derive this key from a token or a field of the workspace snapshot.
struct BotVault {
    let directory: URL
    let workspace: UUID

    private var context: Data { Data(("bot-inbox/v1/" + workspace.uuidString).utf8) }

    private func key(create: Bool) throws -> SymmetricKey {
        let unavailable = ComponentAdapterError.unavailable
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard root >= 0 else { throw unavailable }
        defer { close(root) }
        if create { _ = mkdirat(root, "credentials", 0o700) }
        let folder = openat(root, "credentials", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard folder >= 0 else { throw unavailable }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw unavailable }
        let name = "bot-inbox-" + workspace.uuidString
        let flags = O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC
        var fd = openat(folder, name, flags)
        if fd < 0 && errno == ENOENT && create {
            // A crash may leave an unreferenced pending file, never a partial key.
            let temp = name + ".pending"
            _ = unlinkat(folder, temp, 0)
            let target = openat(folder, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard target >= 0 else { throw unavailable }
            defer { close(target); unlinkat(folder, temp, 0) }
            let random = SymmetricKey(size: .bits256)
            guard random.withUnsafeBytes({ Darwin.write(target, $0.baseAddress, $0.count) }) == 32,
                  fsync(target) == 0,
                  renameatx_np(folder, temp, folder, name, UInt32(RENAME_EXCL)) == 0 else { throw unavailable }
            fd = openat(folder, name, flags)
        }
        guard fd >= 0 else { throw unavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size == 32,
              let bytes = try? file.read(upToCount: 32), bytes.count == 32 else { throw unavailable }
        return SymmetricKey(data: bytes)
    }

    static func encode(_ ledger: BotLedger) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(ledger)
        guard bytes.count <= 16 << 20 else { throw ComponentAdapterError.limit }
        return bytes
    }

    func seal(_ bytes: Data, initial: Bool) throws -> Data {
        guard let sealed = try AES.GCM.seal(bytes, using: key(create: initial), authenticating: context).combined
        else { throw ComponentAdapterError.unavailable }
        return sealed
    }

    func read(_ ciphertext: Data?) throws -> BotLedger {
        guard let ciphertext else { return BotLedger() }
        guard ciphertext.count <= (16 << 20) + 28,
              let box = try? AES.GCM.SealedBox(combined: ciphertext),
              let bytes = try? AES.GCM.open(box, using: key(create: false), authenticating: context),
              let ledger = try? JSONDecoder().decode(BotLedger.self, from: bytes),
              ledger.version == 1 else { throw ComponentAdapterError.unavailable }
        return ledger
    }
}
