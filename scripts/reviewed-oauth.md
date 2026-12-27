# Dedicated OAuth registrations

The workspace host owns these registrations. Ordinary users, installed
components, paired devices and remote configuration cannot supply client IDs,
endpoints or application credentials. Signed standard OAuth profiles remain a
separate mechanism. Fastmail uses its dedicated dynamic registration. Apple
capabilities depend on signing and system authorization.

## Review and rebuild

1. Obtain a public client for one service, purpose and environment. Confirm
   public-client support without a shared secret, the exact callback or device
   flow, identity, approved access, refresh, revocation or manual disconnect,
   and permission to distribute to that environment. Keep the supporting
   material with the reviewer. A testing approval covers only the named test
   audience. A production approval requires its own review.
2. Add a typed entry to the matching array in
   [TrustedOAuthCatalog.swift](../Sources/AidesServer/Components/OAuth/TrustedOAuthCatalog.swift).
   Use the same service in the slot and review. A reference such as
   `gmail.testing.1` indexes the review by service, environment and positive
   numeric record number. Include only approved public identifiers, the exact
   checks and a ceiling of approved platform scopes. Use the reviewed scope
   mappings where required. Never copy secrets, access tokens, credential
   files, user data, test account details or third-party descriptors into the
   repository. Leave the entry absent when any requirement is unresolved.
3. Check [the validator](../Sources/AidesServer/Components/OAuth/TrustedOAuthChecks.swift)
   and [synthetic examples](../Tests/AidesServerTests/TrustedOAuthTests.swift).
   Run the commands below from the repository root. This compiles the real
   validator against each catalog and checks its behavior in isolated builds.
   CI and release preflight reject invalid records. A normal debug server
   selects neither catalog. The testing flag fails to compile in a release
   target.

   ```sh
   bash scripts/check-oauth-registrations.sh
   python3 scripts/test-oauth-registrations.py
   AIDES_ENABLE_MLX=0 swift test --filter TrustedOAuthTests
   AIDES_ENABLE_MLX=0 swift build --configuration debug --product AidesServer -Xswiftc -DAIDES_OAUTH_TESTING
   ```

4. Use an isolated test workspace and an approved test account. Exercise each
   enabled capability, denied access, rotation, pairing loss and disconnect.
   Record what was actually observed before requesting a production review.
   A production host requires a new reviewed build with
   `swift build --configuration release --product AidesServer` and the usual
   distribution checks. Never ship a debug or testing server.
5. To disable a registration, remove its entry, rerun preflight and deploy
   the rebuilt host. No other environment, service or purpose is substituted.
   Existing data remains local. Revoke platform grants separately if required,
   especially when retiring a client. A new client needs a new authorization.
   Removing a row cannot revoke a grant held by a previously distributed binary.

## Boundaries

- Use four independent Google projects and clients per environment for
  Gmail, Gmail Agent, Google Drive and Google Drive Agent. A Picker approval
  belongs to its corresponding Drive client. Agent registrations require
  Standard quota, verified deletion, distinct tool digests and the original
  acquisition time. Expired reviews block requests after 30 days. Recheck
  eligibility and remove expired technical data before rebuilding.
- Outlook and OneDrive require separate delegated Entra clients. No tenant,
  application permissions or wildcard grants may be supplied by the user.
- GitHub App records carry their numeric app ID, owner, slug, name and minimal
  repository permissions. The dedicated device flow requests only
  `offline_access`. Installation and repository access are checked separately.
- Cloudflare OAuth maps the local permission `account.read` to the remote
  `account-settings.read` scope. `zone.read` remains mandatory and `dns.read`
  is optional. Only these exact read mappings and `offline_access` are eligible.
  The separate API token route retains its existing local permissions.
- Vercel product
  permissions are checked separately from its identity and refresh scopes.
  Do not infer product access from a successful browser login.
- An approved ceiling never adds permissions to an account. The host checks
  the current client and requested scopes before use and verifies what was
  actually granted. Retired-client cleanup can only use pinned original
  credentials and the adapter's fixed revocation route.

## Google and Microsoft test reservations

The public desktop IDs for the first six tests are reserved in
`TrustedOAuth.TestClient.reserved`. A reservation restricts a future review.
It cannot enable a provider, issue a grant or supply any review checks.
Preflight compares both catalogs against the reservations, rejects project
reuse and checks that the compiled release catalog excludes the test IDs.
An inactive row is expected until a reviewer supplies the evidence in step 1.
Never copy a synthetic review, tool digest or acquisition time into a catalog.

| Service | Initial local selection | Business scope |
|---|---|---|
| Gmail | mail.list | gmail.readonly |
| Gmail Agent | mail.agent, mail.list, mail.local | gmail.messages.readonly |
| Google Drive | drive.list | drive.file |
| Google Drive Agent | drive.agent, drive.list, drive.local | drive.file |
| Outlook | mail.list | Mail.ReadBasic |
| OneDrive | drive.read | Files.Read |

Google login includes openid. Each separately approved Drive Picker requests
only drive.file. Microsoft login includes openid, offline_access and User.Read.
The reserved Google clients use a seven-day upper bound starting at browser
handoff. Renewal can shorten this window but cannot extend it. Respect earlier
provider rejection and require new consent on expiry. A later test of message
bodies or file contents needs a separate change to the local ceiling, even
when the business scope stays the same.

Run the registration checks and the ordinary Debug tests first. In the Aides
workspace use the lock wrapper for each command.

```sh
../with-aides-lock bash scripts/check-oauth-registrations.sh
../with-aides-lock python3 scripts/test-oauth-registrations.py
AIDES_ENABLE_MLX=0 ../with-aides-lock swift test --filter 'TrustedOAuth|Gmail|GoogleDrive|Outlook|OneDrive|Entra|OAuthIdentityChoice|MailConsent|ComponentBrowserSignIn'
```

The loopback tests bind actual random ports, send synthetic callbacks and
check the PKCE verifier and identical redirect at a local TLS peer. They do
not prove that Microsoft accepts a runtime port or that Google permits
secretless exchange. Before any live test, obtain dedicated accounts with
synthetic content and a scoped test review. Build the dedicated debug host
from step 3. Confirm preflight shows only the intended active test rows.
Repeat both Entra routes with two distinct ports and personal and organizational
identities. Record only service, scope names, port, path and outcome. Remove
the review and rebuild to stop new use. Independently revoke existing grants.
