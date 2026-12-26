# Reviewed OAuth relay

This module belongs on a separate, trusted service. No provider client secret
belongs in AidesCore, the desktop, a workspace, a component or a release
artifact. No listener, client registration, principal, deployment or region is
enabled here. The public review lists start empty. Unapproved products must
remain unavailable in Settings.

## Registration and admission

1. Review the specific delegated application, environment, distribution terms,
   data residency, allowed tenants, supported regions, logout, permissions and
   callback for each product separately. Reserve a distinct upstream client,
   relay public client and immutable positive review revision per product.
   Separate testing and production hosts, accounts, app registrations and
   deployments. Feishu and Lark need separate regional deployments. Do not
   share Atlassian applications between Jira and Confluence.
2. Use the trusted deployment's secret manager for the provider client and
   secret. Configure one `createRelay` instance per reviewed row. Set `id`,
   HTTPS `origin`, `environment` (testing or production), numeric `review`,
   Unix-seconds `expires`, distinct public `clientID`, private `client` and
   `secret`, approved `scopes` including mandatory identity grants, and
   `approved` only after review. Pin the exact `shop` hostname for Shopify.
   Granting protected orders requires separate `protectedOrdersReviewed`
   approval. Never derive any of these fields from an HTTP request.
3. The issuer is the origin followed by
   `/oauth/v1/{environment}/{id}/{review}`. Register exactly the HTTPS issuer
   plus `/callback` with the upstream provider. The relay exposes only
   browser GET `/authorize` and `/callback`, and form POST `/token` and
   `/revoke` under the issuer. The desktop uses a separate PKCE client whose
   only redirect is `http://127.0.0.1:{port}/oauth/{id}` on an ephemeral
   unprivileged port. Leave browser redirection to the system browser.
4. Install behind authenticated HTTPS ingress. The trusted gateway must
   authenticate the browser session on both GETs and call
   `relay.handle(request, principal)` with the same opaque, server-derived
   principal. Never take that identity from query parameters or untrusted
   request headers. Inject `permits({principal,issuer,clientID,scopes})`
   from a live entitlement service. It must verify that user, environment,
   release, tenant, product and exact scope selection on every check, returning
   true only while admission is current. The asynchronous handler checks the
   original principal before and after upstream exchange and refresh. A PKCE
   verifier or OAuth client ID cannot substitute for this admission.
5. Restrict ingress to the canonical authority, reject overlong or ambiguous
   requests at the edge, disable response caching and all URL, header and
   body logging, reject CORS, set an upstream deadline and rate-limit per
   principal and source. Restrict egress to the exact product HTTPS token,
   introspection, installation metadata and withdrawal destinations.
   Use native fetch with verified
   TLS and no redirect following. The injected send hook exists for testing.
   Do not deploy the loopback test transport.
6. For desktop OAuth products, add the matching public metadata to the source-reviewed
   [catalog](../../Sources/AidesCore/ReviewedRelay.swift). Specify the official
   repository ID, fixed local-to-remote scope map, checks and expiry. Pin
   Shopify's exact HTTPS shop endpoint. Rebuild the signed application and
   verify paired-client consent. Production and dedicated testing builds
   must use their respective rows. Exercise revocation and an independently
   verified user grant before enabling distribution. Keep incomplete reviews
   absent. Never add a row only to satisfy a test.

## Runtime boundaries

The handler holds authorization state for up to five minutes and one-time
return codes for one minute. The callback checks its own random state, a
browser-bound cookie, product and principal. The upstream code stays at the
relay. Only the desktop code can be exchanged using the initiating workspace's
S256 verifier and redirect. A refresh grant is an opaque, rotating handle.
No vendor refresh token goes to a desktop. At most 1,000 live records are
held per instance. Use a single isolated process per issuer. Restart,
rotation ambiguity, review expiry or a missing handle requires fresh user
consent. There is no session recovery via shared disk or a fallback token.
Shut down with `relay.close()`. A process restart cannot revoke a provider
grant. Users should also remove the connected app in the provider's settings.

The upstream access token goes to the workspace vault for direct restricted
requests. The relay never fetches boards, documents, health data or orders.
Only Miro needs the current access token in relay memory for revocation.
The workspace separately checks package identity, installation, account,
scopes, subject and binding generation. Revoke the relay grant on disconnect.
Only a documented positive upstream response counts as accepted. When the
provider does not support a reviewed revocation call or a receipt is missing,
report withdrawal as unconfirmed and guide the user to provider settings.
Local deletion and token expiry alone provide no upstream confirmation.

| Product | Required checks and constraints |
| --- | --- |
| [Asana](https://developers.asana.com/docs/oauth) | Require scoped authorization, PKCE and the user's numeric ID from the current-user endpoint. Introspect absent token scope. Revoke with the vendor refresh token. |
| [Jira](https://developer.atlassian.com/cloud/jira/platform/oauth-2-3lo-apps/) and [Confluence](https://developer.atlassian.com/cloud/confluence/oauth-2-3lo-apps/) | Require read:me and offline_access in addition to the exact product scopes. Verify the Atlassian account with /me. Check accessible sites and product permission before every operation. |
| [Feishu](https://open.feishu.cn/document/authentication-management/access-token/get-user-access-token) and [Lark](https://open.larksuite.com/document/authentication-management/access-token/get-user-access-token) | Use each region's user grant and offline_access. Verify tenant_key and open_id from user_info on every exchange. No app identity, tenant token or cross-region retry. |
| [Miro](https://developers.miro.com/docs/getting-started-with-oauth) | Enable expiring user tokens. The complete registered scope set must match the user selection. Verify team and user IDs. [Revoke](https://developers.miro.com/reference/revoke-token-v2) with the corresponding current access token. |
| [Polar](https://www.polar.com/polar-api-v4/) | Grant sleep and training separately. Use an unrelated opaque subject per consent chain. Never link separate logins from jti or personal details. No profile request. |
| [Shopify](https://shopify.dev/docs/apps/build/authentication-authorization/authenticate-standalone-apps) | Check exact shop, signed callback and timestamp. Require per-user online tokens. Check user and installation permissions independently. No refresh, offline access, write or historical order scope. Reconnect after expiry. |

## Regional folder and document permissions

Register Feishu and Lark independently. The desktop and host validate the
local names against the matching region. The relay rechecks the registration
and each selected set before redirecting or sending credentials. Require
`offline_access` separately on both regional grants.

| Local permission | Feishu | Lark | Prerequisites |
| --- | --- | --- | --- |
| `folder.read` | `space:document:retrieve` | `drive:drive:readonly` | Required on every grant |
| `docs.read` | `docx:document:readonly` | `docx:document:readonly` | Folder access |
| `docs.write` | `docx:document:write_only` | `docx:document` | Folder and document read |
| `base.read` | `bitable:app:readonly` | `bitable:app:readonly` | Folder access |
| `base.create` | `base:record:create` | `base:record:create` | Folder and Base read |
| `base.update` | `base:record:update` | `base:record:update` | Folder and Base read |

Users can choose folder access alone, document access, Base access or
both. No missing prerequisite is added silently. A create grant gives no
update authority. Changing regions requires a new sign-in.

For the other reviewed products, compare the compiled
`ReviewedRelay.Product.permissions` with the operation contracts and
`checkGrantScopes` in this directory. Asana requires user, workspace,
project and task reads. Comment creation also requires story read. Jira
requires work read. Confluence requires page, metadata and space reads.
Do not substitute a broader legacy grant. Polar metrics stay independent.
Shopify order approval remains separate from product and inventory access.

## Shopify catalog and optional orders

Keep the review absent until an approved development store demonstrates the
complete flow. Shopify documents [managed optional permissions](https://shopify.dev/docs/apps/build/authentication-authorization/manage-access-scopes)
and [standalone online authorization](https://shopify.dev/docs/apps/build/authentication-authorization/authenticate-standalone-apps)
separately. Verify that the **same** registration supports both before enabling
orders. Keep orders disabled if the two paths cannot be combined. Do not
switch to offline tokens, legacy installation or required order access.

1. For the catalog, register only `read_products` and `read_inventory`. To
   offer orders, independently review protected data access, fix the admin
   `storeHandle` and exact permanent `shop` domain to the same shop, and
   verify the deployed [app configuration](https://shopify.dev/docs/apps/build/cli-for-apps/app-configuration).
   The managed registration must have the following access section.

   ```toml
   [access_scopes]
   scopes = "read_products,read_inventory"
   optional_scopes = ["read_orders"]
   use_legacy_install_flow = false
   ```

2. Only after those checks, set `managedInstallation` and
   `protectedOrdersReviewed` to true and add `read_orders` to the server
   review ceiling. Require independent approval in the signed desktop review
   as well. Start a new review revision for changes. Do not request order
   access on a catalog user's behalf.
3. Offer a separate merchant action through an authenticated, CSRF-protected
   gateway POST. Call `relay.requestShopifyOrders(verifiedPrincipal)` from
   the gateway only. Inject `canManageShopifyOrders` alongside `permits`.
   It must verify the current administrator's authority for the exact
   issuer, release, public client, store domain, handle and optional scope.
   The action returns a private 303 redirect to Shopify admin for
   `optional_scopes=read_orders`. It never exchanges a code, records consent
   or issues access. The relay's public handler has no route for this action.
4. After merchant consent, reconnect in Aides with catalog and orders
   explicitly selected. The per-user OAuth `scope` parameter cannot prove
   installation consent. The signed callback, shop, online user ID and
   lifetime must pass. The user's `associated_user_scope` must exactly equal
   the selection. The app's `scope` must contain it, fit the review ceiling
   and exactly match [currentAppInstallation.accessScopes](https://shopify.dev/docs/api/admin-graphql/latest/queries/currentAppInstallation).
   Permit only the fixed shop's `/admin/api/2026-10/graphql.json` for this
   metadata check. It also verifies `shop.myshopifyDomain`. No order fields
   are requested. Staff with narrower catalog privileges can connect using
   those exact privileges.
5. A merchant may decline or revoke the optional grant. Reject stale or
   ambiguous order evidence. The host separately rechecks installation
   grants at order read time. Reconnect with just products and inventory
   after withdrawal. If the user token still includes orders, reject it
   and verify removal in Shopify before reconnecting. Confirm both the
   refusal and downgrade paths in the approved store before release.

## Miro read and edit registrations

Miro grants the registered app's full permissions. Keep one public PKCE
profile for the workspace and paired devices, with distinct confidential
registrations at the relay. The two Miro apps can use the same reviewed
HTTPS callback because the issuer binds each pending flow to its own
one-time state and exact scope selection.

1. Set the primary registration's `scopes` to `["boards:read"]` only. Map
   desktop `read` to `boards:read`. This is sufficient for a read-only build.
2. To add editing, independently review a second Miro app with expiring user
   grants. Supply an optional server-side `miroEditor` row with separate
   `client`, `secret`, `review`, `expires`, explicit `approved`, matching
   `environment` and exact `scopes` of `["boards:read","boards:write"]`.
   Add `write` mapped to `boards:write` alongside the existing desktop read
   permission. Assign a new issuer revision whenever either registration
   changes. Never store either secret in the desktop review.
3. Check `upstreamReview` in the deployment's `permits` callback against
   the current user's entitlement for that specific app. Read-only consent
   always selects the primary registration, including on an edit-capable
   build. Only explicit read and write consent selects the editor. A missing,
   expired or revoked editor cannot be replaced with another registration.
   Refresh and withdrawal use the original selection. Switching modes
   requires new consent. Each grant must match the selected registration's
   exact scopes and the team and user binding.

Sentry's internal read-only integration stays outside this relay. Public
Sentry integrations require their own installation-specific authorization
and distribution review. Neither can register as a relay product.

## HubSpot remote MCP

The [remote MCP connector](https://developers.hubspot.com/docs/apps/developer-platform/build-apps/integrate-with-the-remote-hubspot-mcp-server)
uses a dedicated HubSpotReview in the workspace's MCP adapter. Keep that
review and the relay registration absent until the administrator has granted
access, distribution is approved and the exact tool descriptions are reviewed
and pinned. Use a separate connector for each environment. No unattended
operation or REST credential fallback is permitted.

- Set the issuer product to `hubspot`, desktop `scopes` to just `["read"]`,
  and the independently verified numeric `appID` to the connector's app ID.
  Set `upstreamScopes` to the exact reviewed read-only permissions observed
  during an approved installation. Include the deals read permission. The
  relay rejects unknown, sensitive and write scopes. This list is a check on
  granted permissions. It is never sent to the authorization endpoint.
- The desktop supplies `resource=https://mcp.hubspot.com` on authorization,
  code exchange and refresh. The relay enforces the same audience upstream
  and uses a second, independent PKCE verifier. It compares
  [protected resource metadata](https://mcp.hubspot.com/.well-known/oauth-protected-resource)
  and [authorization server metadata](https://mcp.hubspot.com/.well-known/oauth-authorization-server)
  against the built-in endpoints before login, exchange and refresh. The
  connector secret goes only to the fixed token and introspection endpoints
  in a form body. The relay never executes a CRM tool.
- The deployment's `permits` callback must require an active interactive
  session. It receives the resource and reviewed upstream permissions. Once
  the grant is introspected it also receives the verified portal and user
  pair in `subject`. Verify the principal may use that exact pair, and deny
  any change or expired session. The workspace independently checks
  `get_user_details` and enforces the approved tool descriptors.
- Verify the [v3 introspection contract](https://developers.hubspot.com/docs/api-reference/legacy/authentication/manage-oauth-tokens)
  using an approved test account before activation. In addition to the
  documented active access token, client, app, user, portal, granted scopes
  and remaining lifetime, require explicit MCP audience evidence in `aud`
  or `resource`. The general v3 example does not establish whether the MCP
  service returns this evidence. Missing proof, altered metadata or a scope
  mismatch keeps the integration closed. Never capture a raw token reply.
- Disconnect consumes the relay refresh handle. Without an approved upstream
  revocation endpoint, confirm removal in HubSpot's connected apps. Reinstall
  and review a new issuer revision before using changed permissions.

## Offline checks

Run `node --test scripts/OAuthRelay/*.test.mjs` on Node 24 with loopback
available. The only listener binds to an ephemeral IPv4 loopback port.
Use `swift test --filter GroupRelayOAuthTests` for the host contract.
Both suites use synthetic credentials. Neither demonstrates live vendor
access or production eligibility.
