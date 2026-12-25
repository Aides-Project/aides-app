#!/usr/bin/env python3
"""Build the production resolver with synthetic reviews in disposable sources."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

SOURCE = Path(__file__).resolve().parents[1] / "Sources/AidesServer/Components/OAuth"
ROW = '''
    .init(service:.gmail,registration:.init(
        review:.init(environment:.ENVIRONMENT,service:.gmail,reference:"gmail.ENVIRONMENT.1",
            checks:[.publicClient,.identity,.refresh,.revocation,.distribution,.loopbackPKCE,.limitedUse,.humanOnly],
            scopes:["openid","https://www.googleapis.com/auth/gmail.readonly"]),
        clientID:"PROJECT-example.apps.googleusercontent.com"))
'''


def build_matrix(root):
    # Keep the actual compile guards and environment selection. Discard all
    # source registrations, including any added after these tests were written.
    template = (SOURCE / "TrustedOAuthCatalog.swift").read_text()
    (root / "main.swift").write_text('''
        import Foundation
        let catalog = TrustedOAuth.Catalog(testing:TrustedOAuth.testing, production:TrustedOAuth.production)
        let selected = TrustedOAuth.registration(.gmail)
        if !catalog.valid() {
            precondition(selected == nil)
            print("blocked")
        } else if let row = selected {
            let project = row.environment == .testing ? "101" : "202"
            precondition(row.googleProject == project[...])
            precondition(!row.permits(client:row.clientID,requested:["https://www.googleapis.com/auth/gmail.send"]))
            print(row.environment.rawValue)
        } else {
            print("off")
        }
    ''')
    debug = ["-DDEBUG"]
    testing = debug + ["-DAIDES_OAUTH_TESTING"]
    production = ["-DAIDES_RELEASE_BUILD", "-O"]

    def check(name, flags, expected, test="", live=""):
        source = template
        for table, project in (("testing", test), ("production", live)):
            marker = "static let " + table + ": [Entry] = ["
            start = source.index(marker) + len(marker)
            end = source.index("\n    ]", start)
            entry = ROW.replace("ENVIRONMENT", table).replace("PROJECT", project) if project else ""
            source = source[:start] + entry + source[end:]
        catalog = root / "TrustedOAuthCatalog.swift"
        catalog.write_text(source)
        args = ["swiftc", "-swift-version", "6", "-module-cache-path", root / "modules",
                SOURCE / "TrustedOAuth.swift", SOURCE / "TrustedOAuthChecks.swift", catalog,
                root / "main.swift", *flags, "-o", root / "check"]
        if expected == "compile-error":
            result = run(args, capture_output=True, text=True)
            if not result.returncode or "restricted to dedicated debug builds" not in result.stderr:
                raise RuntimeError(name)
        else:
            run(args, check=True)
            result = run([root / "check"], check=True, capture_output=True, text=True)
            if result.stdout.strip() != expected:
                raise RuntimeError(name)
        print("PASS", name)

    check("empty", production, "off")
    check("isolated test", testing, "testing", "101", "202")
    check("ordinary debug", debug, "off", "101", "202")
    check("isolated release", production, "production", "101", "202")
    check("client reused across environments", testing, "blocked", "101", "101")
    check("malformed public client", production, "blocked", "101", "untrusted")
    check("withdrawn without fallback", production, "off", "101")
    check("test flag in release", testing + production, "compile-error", "101", "202")


if __name__ == "__main__":
    with TemporaryDirectory(prefix="aides-registration-test-") as directory:
        build_matrix(Path(directory))
