# Google service registrations

The host catalog in [EcosystemGoogleOAuth.swift](../Sources/AidesServer/Accounts/EcosystemGoogleOAuth.swift)
starts empty. A connector or successful login to another Google product cannot
enable these routes. Keep unapproved rows absent.

## Review each connection

1. Use a separate Cloud project and public **Desktop app** client for each
   service, human or Agent purpose, and environment. Confirm the project is
   distinct from Gmail, Drive, all other registrations and any public API
   keys. Revocation can affect other grants in the project. Do not share
   registrations between test and production.
2. Verify the exact distribution audience, official package repository and
   numeric ID, branding, consent screen, API enablement, verification,
   region, quota, data use, deletion process and organization policy. Record
   the evidence outside the repository. Workspace also requires the applicable
   usage tier and administrator review. Agent projects require separate
   AI-agent client and MCP API approval, tool pins and quotas. File projects
   require Drive API and Picker approval tied to their own client and project.
3. Follow [Google's installed app flow](https://developers.google.com/identity/protocols/oauth2/native-app).
   Verify a system-browser callback to
   `http://127.0.0.1:<port>/oauth/<id>` with state, issuer
   `https://accounts.google.com` and PKCE S256. Test dynamic loopback ports on
   the initiating device, both local and paired. The client must be eligible
   for exchange and refresh without a confidential secret. Require offline
   access, exact scope reporting, and explicit account selection. Changed
   permissions need a new consent for the complete selected scope set.
4. Add a typed `Registration` only to the matching host source catalog.
   Use the exact product, Agent flag, environment, verified repository ID,
   public client ID, positive review record number, explicit audited checks
   from `requiredChecks` and the complete approved remote scope ceiling.
   Increment the reference when the review changes. Do not put credentials,
   grant responses, user IDs or test evidence in the catalog. Review IDs have
   the form `<id>.<environment>.<reference>`. A normal debug server loads no
   rows. Only a dedicated debug build with `-DAIDES_OAUTH_TESTING` loads
   testing registrations. Release builds load production entries.
5. Rebuild and verify discovery against the approved, signed installation.
   A registration requires its own service route and, where applicable,
   matching Picker or MCP review. Exercise denied consent, a second account,
   narrower selection, stale generation, refresh, disconnect, server restart
   and remote revocation. If approval ends, disable the route and review
   existing tokens with the account owner. Unconfirmed withdrawals require
   [manual disconnection](https://myaccount.google.com/connections) and
   cleanup of retained data. Never report remote success from local removal.

## Permissions and sources

Every grant requires `openid` for identity. The remote scope suffixes below
follow `https://www.googleapis.com/auth/`. A write grant for Calendar, Tasks
or YouTube also requires the read selection for verification. File and
library grants cannot be separated by operation at the provider level.
The host separately authorizes each read, mutation, selected object and
purpose. A scope never grants model access.

| ID | Local permission → remote suffix | Service review |
| --- | --- | --- |
| googlecalendar | calendars → calendar.calendarlist.readonly, read → calendar.events.readonly, busy → calendar.events.freebusy, write → calendar.events | [Calendar](https://developers.google.com/workspace/calendar/api/auth), [free/busy](https://developers.google.com/workspace/calendar/api/v3/reference/freebusy/query) |
| googletasks | read → tasks.readonly, write → tasks | [Tasks](https://developers.google.com/workspace/tasks/reference/rest/v1/tasks/insert) |
| googledocs | file → drive.file | [Docs](https://developers.google.com/workspace/docs/api/reference/rest/v1/documents/batchUpdate) |
| googlesheets | file → drive.file | [Sheets](https://developers.google.com/workspace/sheets/api/reference/rest/v4/spreadsheets/batchUpdate) |
| googleslides | file → drive.file | [Slides](https://developers.google.com/workspace/slides/api/reference/rest/v1/presentations/batchUpdate) |
| youtube | read → youtube.readonly, write → youtube.force-ssl | [Playlist items](https://developers.google.com/youtube/data/reference/rest/v3/playlistItems/insert). Recheck the selected channel before private operations. |
| googlebookslibrary | library → books | [My Library](https://developers.google.com/books/docs/v1/reference/mylibrary/bookshelves/addVolume). Keep public searches on the separate Google Books API key. |

For the five Workspace products only, append `agent` for the independent
[official MCP](https://developers.google.com/workspace/guides/mcp-server-tools)
client. The reviewed self-mode endpoint excludes event and task deletion.
Never substitute human REST access for a missing tool or permission.

[OpenID Connect](https://developers.google.com/identity/openid-connect/openid-connect)
ID tokens are verified against Google's fixed JWKS, with issuer, client,
authorized party, times, optional access-token hash and subject checks.
The same access token must resolve to that exact user through UserInfo.
A refresh without an ID token still requires matching UserInfo and the
previously verified subject. No email identity, token inspection endpoint,
shared secret or user-specific configuration is used.

## Local regression

Run `AIDES_ENABLE_MLX=0 AIDES_ENABLE_SPARKLE=0 swift test --filter EcosystemGoogle`.
The test creates a temporary TLS peer and signing key on loopback. It uses
no account and no external OAuth traffic. Rehearse actual approved clients
separately before distribution.
