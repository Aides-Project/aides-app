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
guard catalog.valid() else {
    for (environment, entries) in [(TrustedOAuth.Environment.testing, catalog.testing),
                                   (.production, catalog.production)] {
        for row in entries where catalog.registration(row.service, in:environment) == nil {
            print("Invalid or conflicting OAuth review for \(environment.rawValue)/\(row.service.rawValue)")
        }
    }
    exit(1)
}
print("OAuth registrations checked: \(catalog.testing.count) test and \(catalog.production.count) production")
SWIFT
swiftc -swift-version 6 -D DEBUG -D AIDES_OAUTH_TESTING -module-cache-path "$scratch/modules" \
    TrustedOAuth.swift TrustedOAuthChecks.swift TrustedOAuthCatalog.swift "$scratch/main.swift" -o "$scratch/check"
"$scratch/check"
