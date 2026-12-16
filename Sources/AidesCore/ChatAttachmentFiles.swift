import Darwin
import Foundation

enum ChatAttachmentFileError: LocalizedError {
    case invalidPath
    case tooLarge
    case io

    var errorDescription: String? {
        switch self {
        case .invalidPath: "Choose a regular file or a specific folder outside protected locations."
        case .tooLarge: "The attachment is too large."
        case .io: "The selected attachment could not be read."
        }
    }
}

package enum ChatAttachmentFiles {
    package static func validate(name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255,
              !name.contains("/"), !name.contains("\\"),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !isProtectedComponent(name) else {
            throw ChatAttachmentFileError.invalidPath
        }
    }

    package static func read(_ name: String, in root: URL, maximumBytes: Int) throws -> Data {
        try validate(name: name)
        return try withDirectory(in: root) { directory in
            let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw ChatAttachmentFileError.invalidPath }
            defer { close(fd) }
            var metadata = stat()
            guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1 else {
                throw ChatAttachmentFileError.invalidPath
            }
            guard metadata.st_size <= maximumBytes else { throw ChatAttachmentFileError.tooLarge }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while true {
                let count = buffer.withUnsafeMutableBytes { bytes in Darwin.read(fd, bytes.baseAddress, bytes.count) }
                if count == 0 { return data }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ChatAttachmentFileError.io }
                guard data.count + count <= maximumBytes else { throw ChatAttachmentFileError.tooLarge }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
    }

    package static func list(in root: URL) throws -> [String] {
        try withDirectory(in: root) { directory in
            let copy = dup(directory)
            guard copy >= 0 else { throw ChatAttachmentFileError.io }
            guard let stream = fdopendir(copy) else {
                close(copy)
                throw ChatAttachmentFileError.io
            }
            defer { closedir(stream) }
            var names: [String] = []
            var scanned = 0
            while let item = readdir(stream) {
                scanned += 1
                guard scanned <= 2_000 else { throw ChatAttachmentFileError.io }
                let nameBytes = withUnsafeBytes(of: item.pointee.d_name) { [UInt8]($0.prefix(while: { $0 != 0 })) }
                guard let name = String(bytes: nameBytes, encoding: .utf8),
                      (try? validate(name: name)) != nil else { continue }
                var metadata = stat()
                if fstatat(directory, name, &metadata, AT_SYMLINK_NOFOLLOW) != 0 { continue }
                switch metadata.st_mode & S_IFMT {
                case S_IFDIR: names.append(name + "/")
                case S_IFREG where metadata.st_nlink == 1: names.append(name)
                default: continue
                }
            }
            return names.sorted()
        }
    }

    static func isProtectedComponent(_ name: String) -> Bool {
        let name = name.lowercased()
        let denied: Set<String> = [
            ".git", ".env", ".ssh", ".aws", ".azure", ".gnupg", ".kube", ".docker", ".config",
            ".codex", ".claude", ".aides", ".npmrc", ".netrc", ".pypirc", ".password-store",
            "secret", "secrets", "credential", "credentials", "keychain", "keychains", "certs",
            "certificates", "private_key", "auth.json", "invites", "server.lock", "aides.sqlite3", "aides.sqlite3-wal", "aides.sqlite3-shm"
        ]
        let extensions: Set<String> = [
            "pem", "key", "token", "cert", "cer", "crt", "p12", "pfx", "keychain", "keychain-db", "kdbx", "mobileprovision"
        ]
        return denied.contains(name) || name.hasSuffix(".oauth.json") || name.hasPrefix(".env.") || name.hasPrefix(".aides-") || name.hasPrefix("id_rsa") ||
            name.hasPrefix("id_ed25519") || name.hasPrefix("id_ecdsa") ||
            name.split(separator: ".").last.map { extensions.contains(String($0)) } == true
    }

    package static func withDirectory<Result>(
        in root: URL, operation: (CInt) throws -> Result
    ) throws -> Result {
        let path = root.path
        var rootPieces = path.split(separator: "/").map(String.init)
        guard root.isFileURL, path.hasPrefix("/"), let first = rootPieces.first,
              !rootPieces.contains("."), !rootPieces.contains(".."),
              !rootPieces.contains(where: isProtectedComponent) else {
            throw ChatAttachmentFileError.invalidPath
        }
        // Foundation may shorten these Darwin system aliases. Traverse the
        // actual directory names so O_NOFOLLOW stays in force on every step.
        if ["tmp", "var", "etc"].contains(first) {
            rootPieces.insert("private", at: 0)
        }
        var directory = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw ChatAttachmentFileError.invalidPath }
        defer { close(directory) }
        for part in rootPieces {
            let next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw ChatAttachmentFileError.invalidPath }
            close(directory)
            directory = next
        }
        return try operation(directory)
    }
}
