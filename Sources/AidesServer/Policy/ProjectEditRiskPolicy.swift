import AidesCore
import Foundation

/// Shared by the running tool and the host review path. File identity, the
/// user's requested operations and the request-wide budget are separate gates.
enum ProjectEditRiskPolicy {
    static func content(_ text: String) -> ProjectEditRisk {
        guard text.utf8.count <= ProjectEditBudget.hardFileBytes,
              !text.utf8.contains(where: { $0 < 32 && ![9, 10, 12, 13].contains($0) }),
              ModelContent.classify(text) == .ordinary else { return .blocked }
        return text.unicodeScalars.contains(where: { $0.properties.isBidiControl }) ? .review : .ordinary
    }

    private static let reviewFiles: Set<String> = [
        "agents.md", "agents.override.md", "claude.md", "claude.local.md", "gemini.md",
        "copilot-instructions.md", "skill.md",
        "makefile", "gnumakefile", "justfile", "rakefile", "procfile", "dockerfile", "jenkinsfile",
        "cmakelists.txt", "cmakepresets.json", "cmakeuserpresets.json", "build", "workspace", "buck",
        "build.xml", "meson.build", "build.ninja", "configure", "configure.ac", "sconstruct", "sconscript",
        "package.swift", "package.resolved", "package.json", "package-lock.json", "npm-shrinkwrap.json",
        "composer.json", "deno.json", "deno.jsonc", "gruntfile.js", "gulpfile.js", "binding.gyp",
        "cargo.toml", "cargo.lock", "build.rs", "build.gradle", "pom.xml", "gradlew", "mvnw",
        "requirements.txt", "pyproject.toml", "setup.py", "setup.cfg", "conftest.py", "sitecustomize.py",
        "usercustomize.py", "pipfile", "podfile", "gemfile", "go.mod", "go.sum", "go.work", "yarn.lock", "bun.lock"
    ]
    private static let reviewExtensions: Set<String> = [
        "sh", "bat", "bash", "zsh", "fish", "ksh", "ps1", "cmd", "command", "applescript",
        "xcscheme", "pbxproj", "entitlements", "plist", "toml", "yaml", "yml", "ini", "cfg", "conf",
        "xcconfig", "config", "env", "gradle", "kts", "cmake", "lock", "sql", "service", "desktop", "pth",
        "targets", "props", "proj", "csproj", "vcxproj", "vbproj", "fsproj", "wixproj", "sln",
        "bazel", "bzl", "ninja", "mk", "sbt", "gyp", "gypi", "podspec", "gemspec", "rake"
    ]

    // Include compound names, environment suffixes and provider-issued
    // filenames such as client_secret_<id>.apps.googleusercontent.com.json.
    // Inspect every segment before allowing even a preview of its contents.
    private static let credentialName = try! NSRegularExpression(pattern: [
        #"(?:^|[^a-z0-9])(?:client|consumer|app)?[\W_]*(?:secrets?|credentials?|passwords?|passwd|passcodes?)(?:$|[^a-z0-9])"#,
        #"(?:^|[^a-z0-9])(?:(?:access|refresh|id|auth)[\W_]*)?tokens?(?:$|[^a-z0-9])"#,
        #"(?:^|[^a-z0-9])(?:service[\W_]*account(?:[\W_]*keys?)?|(?:private|signing|api)[\W_]*keys?)(?:$|[^a-z0-9])"#,
        #"(?:^|\.)(?:p8|pkcs8|ppk|jks|keystore|kdbx|pem|p12|pfx|keychain-db)(?:$|\.)"#
    ].joined(separator: "|"))

    // File protection applies to credential stores as well as actual values.
    // A file's base name does not declare a structured record field.
    private static let credentialFiles: Set<String> = [
        "password", "passwd", "passcode", "secret", "clientsecret", "token", "accesstoken", "refreshtoken",
        "idtoken", "apikey", "privatekey", "otp", "verificationcode", "authorization", "cookie", "setcookie",
        "credential", "credentials", "headers", "密码", "私钥", "验证码", "令牌", "密钥"
    ]

    static func target(_ path: String) -> ProjectEditRisk {
        guard let checked = try? ProjectRelativePath(path) else { return .blocked }
        var risk = ProjectEditRisk.ordinary
        for part in checked.components {
            let name = part.precomposedStringWithCompatibilityMapping.lowercased()
            let stem = (name as NSString).deletingPathExtension
            guard credentialName.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) == nil,
                  !credentialFiles.contains(stem.filter { $0.isLetter || $0.isNumber }),
                  ModelContent.classify(name) == .ordinary else { return .blocked }
            if ["hooks", "launchagents", "launchdaemons", "buildsrc"].contains(name) { risk = .review }
        }
        let name = checked.leaf.precomposedStringWithCompatibilityMapping.lowercased()
        let stem = (name as NSString).deletingPathExtension
        if reviewFiles.contains(name) || reviewExtensions.contains((name as NSString).pathExtension) ||
            ["settings", "config", "permissions", "policy", "access", "roles", "security"].contains(stem) ||
            stem.hasSuffix(".config") || name.hasSuffix(".instructions.md") ||
            name.hasPrefix("dockerfile.") || name.hasPrefix("makefile.") || name.hasPrefix("package@swift-") {
            return .review
        }
        return risk
    }

    static func risk(_ items: [ProjectEditItem], prior: [ProjectEditItem] = []) -> ProjectEditRisk {
        var risk = ProjectEditBudget.classify(items, prior: prior)
        guard risk != .blocked else { return .blocked }
        for item in items {
            for name in [item.name, item.destination].compactMap({ $0 }) {
                switch target(name) {
                case .blocked: return .blocked
                case .review: risk = .review
                case .ordinary: break
                }
            }
            for text in [item.before, item.after].compactMap({ $0 }) {
                switch content(text) {
                case .blocked: return .blocked
                case .review: risk = .review
                case .ordinary: break
                }
                if text.hasPrefix("#!") || text.hasPrefix("\u{feff}#!") { risk = .review }
            }
            if item.kind == .move || item.kind == .delete { risk = .review }
            if item.kind == .modify {
                guard let before = item.before, let after = item.after else { return .blocked }
                if destructive(before, after) { risk = .review }
                // Never let individually small replacements erase the first
                // verified version by distributing them over multiple calls.
                let key = try? ProjectRelativePath(item.name).key
                if let first = prior.first(where: { previous in
                    previous.status == .verified && (try? ProjectRelativePath(previous.destination ?? previous.name).key) == key
                }), let initial = first.before, destructive(initial, after) { risk = .review }
            }
        }
        return risk
    }

    /// Bound work even for a 1 MiB single line. Count unchanged meaningful
    /// scalars, never common UTF-8 continuation bytes or padding. Preserve
    /// ordinary insertions and local edits. Large/dispersed hunks go to review.
    private static func destructive(_ before: String, _ after: String) -> Bool {
        guard !before.isEmpty else { return false }
        let original = before.unicodeScalars.filter { !$0.properties.isWhitespace && $0 != "\u{feff}" }
        let candidate = after.unicodeScalars.filter { !$0.properties.isWhitespace && $0 != "\u{feff}" }
        guard !candidate.isEmpty else { return true }
        guard !original.isEmpty else { return false }
        var prefix = 0
        for (left, right) in zip(original, candidate) {
            guard left == right else { break }
            prefix += 1
        }
        var retained = prefix
        for (left, right) in zip(original.dropFirst(prefix).reversed(), candidate.dropFirst(prefix).reversed()) {
            guard left == right else { break }
            retained += 1
        }
        return retained * 2 < original.count
    }
}
