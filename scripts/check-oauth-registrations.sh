#!/bin/bash
# Compile and validate the host's own reviewed catalog, with no network access,
# credentials, provisioned workspace, or dependency on a running App Server.
set -euo pipefail
cd "$(dirname "$0")/../Sources/AidesServer/Components/OAuth"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/aides-oauth-check.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
cat > "$scratch/main.swift" <<'SWIFT'
import Foundation
let catalog = TrustedOAuth.Catalog(testing:TrustedOAuth.testing, production:TrustedOAuth.production)
#if DEBUG && !AIDES_RELEASE_BUILD
let reservations = TrustedOAuth.TestClient.reserved
let projects = reservations.compactMap(\.googleProject)
guard Set(reservations.map(\.service)).count == reservations.count,
      Set(reservations.map(\.clientID)).count == reservations.count,
      Set(projects).count == projects.count else {
    print("Conflicting OAuth test reservations")
    exit(1)
}
let binary = try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
for client in reservations {
    guard binary.range(of:Data(client.clientID.utf8)) == nil else {
        print("OAuth test identifier in release catalog for \(client.service.rawValue)")
        exit(1)
    }
    let active = TrustedOAuth.registration(client.service)?.clientID == client.clientID
    print("OAuth test reservation \(client.service.rawValue) \(active ? "active" : "inactive")")
}
#else
guard TrustedOAuth.buildEnvironment == .production, catalog.testing.isEmpty else { exit(1) }
#endif
guard catalog.valid() else {
    for (environment, entries) in [(TrustedOAuth.Environment.testing, catalog.testing),
                                   (.production, catalog.production)] {
        for row in entries where catalog.registration(row.service, in:environment) == nil {
            print("Invalid or conflicting OAuth review for \(environment.rawValue)/\(row.service.rawValue)")
        }
    }
    exit(1)
}
#if DEBUG && !AIDES_RELEASE_BUILD
print("OAuth registrations checked: \(catalog.testing.count) test and \(catalog.production.count) production")
#endif
SWIFT
swiftc -swift-version 6 -D AIDES_RELEASE_BUILD -O -module-cache-path "$scratch/modules" \
    TrustedOAuth.swift TrustedOAuthChecks.swift TrustedOAuthCatalog.swift "$scratch/main.swift" -o "$scratch/release"
"$scratch/release"
swiftc -swift-version 6 -D DEBUG -D AIDES_OAUTH_TESTING -module-cache-path "$scratch/modules" \
    TrustedOAuth.swift TrustedOAuthChecks.swift TrustedOAuthCatalog.swift "$scratch/main.swift" -o "$scratch/check"
"$scratch/check" "$scratch/release"
