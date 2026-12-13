# Run Aides v1 on macOS

Aides targets macOS 15 and later. Install Aides from a DMG, then open the app.
The workspace opens immediately while the bundled App Server starts and pairs
with the app. For a local development DMG, run this from the repository root
with Xcode, Swift 6.2 or later, and the Xcode Metal Toolchain:

```sh
scripts/macos/package.sh
```

Open **Settings → Server & Devices** to view the server address and service
status, create a pairing code, or change the mode of this Mac. To connect to
another Mac, use its private HTTPS address and a pairing code. Aides stops its
local service and removes the old local workspace after verifying the target
server and obtaining confirmation when the local workspace contains data.
Moving back to **Run on This Mac** starts a new local workspace. A remote
workstation's conversations stay on that server when this Mac
switches away.

The initial local server directory is `~/Library/Application Support/Aides`.
For server development, run `swift run AidesServer serve` with a separate
`AIDES_DATA_DIR` and port.

## Local and cloud execution

Open **Settings → Models → Local Models → Add Models**, search for a model,
and choose its quantization. Downloads run on the Mac hosting the App Server.
The same settings show download progress from a paired client, and the host can
use verified downloads offline. Apple silicon and a Metal-capable GPU are
required for local inference. The DMG includes the MLX runtime and Metal
resources.

Choose a model next to Send. Aides remembers the selection for that
conversation. Local models can read attached text files and immediate folder listings.
Attach one image to a vision model, or review locally recognized text for a text model.
Small PDFs need a text layer. Import larger material through a library. The app sends those snapshots only to the selected
local model. It keeps attachment names in the conversation history.
In **Local Models → Runtime settings**, choose the context window for each
model. The default is 64K or the model's lower supported maximum. Models load
on demand. Model files are cached on the host outside the workspace.

Older model references stay in history. To continue a chat bound to an older
model, download an MLX model and select it in the conversation.

In **Settings → Models**, add and enable the cloud connection you want to use.
For the ChatGPT plan, sign in with OpenAI on the Mac running the server. An
enabled connection's models appear in the conversation model menu. A cloud
conversation can replay recent completed turns previously sent to that same
model and connection. Local attachments remain local, and Aides keeps the model
and billing route you selected.

## Context and components

Open **Settings → Components** to review installed packages. In **Area Settings →
Add Components**, enable Documents, import the library folder and enable Review
a specification. Use **Settings → Memory & Instructions** to inspect or correct
stored information. See the [context walkthrough](context.md) for an isolated test.

## Add another Mac

The HTTP server binds to loopback. Put it behind a private HTTPS connection
that the other Mac can reach and whose certificate it trusts. Generate a
one-time invite on the host or from the Devices settings of an already paired
client. Enter the private HTTPS address and code on the other Mac. See the
[private networking example](../scripts/macos/README.md).

## SwiftUI Canvas previews

Open [AidesCanvas.xcodeproj](../AidesCanvas.xcodeproj) in Xcode and select
**Aides Canvas → My Mac**. Open a view under **AidesDesktop**, such as
`ChatView.swift`, and choose **Editor → Canvas**, then **Resume**.
This Debug-only app target uses sample data and does not start the App
Server. Keep using `Package.swift` for the regular build and tests.

## Build and verify

Use `swift test` for tests and `python3 scripts/test-server.py /path/to/AidesServer`
for the loopback smoke test on isolated data. The test script uses Python's
standard library and never calls live model accounts. Use
`scripts/macos/package.sh` to create a development DMG from a release build.
Production signing, notarization and the Sparkle update feed require
maintainer credentials.
