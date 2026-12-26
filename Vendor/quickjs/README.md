# QuickJS for AidesComponentRunner and AidesCanvasRunner

Unmodified subset of [QuickJS 2026-06-04](https://bellard.org/quickjs/quickjs-2026-06-04.tar.xz).
The downloaded archive has SHA-256 `b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a`.
License terms are in LICENSE. The distribution copies this notice to its Resources/Licenses directory.

Use only from the isolated helpers. The server and desktop do not link the engine.
No quickjs-libc, std, os, module loader or command-line interpreter is included.
To update, verify the upstream release and replace the same source and header files,
keeping quickjs.h under include. Update VERSION and the SwiftPM build definition.
Re-run adapter and canvas runner tests and the macOS package verification after each engine update.
