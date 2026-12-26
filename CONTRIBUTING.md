# Contributing to Aides

Start with the [build and test instructions](README.md#build-and-test). Use isolated workspaces, synthetic accounts and temporary caches for tests. Keep personal data, credentials and private file paths out of fixtures, logs and screenshots.

## Desktop images

For each new icon, illustration, banner, cover, preview or thumbnail, follow the [shared image guide](scripts/macos/desktop-images.md). Use `CenterArt(entry: entry, kind: "color", size: 38)` for an authorized catalog entry or `ArtworkView` with an `ImageSource` for other content. Keep SF Symbols native.

In the change description, cover these review questions.

- Who can see the image, which cache layers can it use and what revokes access? Private or temporary content defaults to memory only. Check expiry and late replies after a scope change.
- Which tests show a warm first frame, correct offline behavior and a safe fallback? Include request counts and redacted captures from first frame to steady state at the affected scales in both themes.
- Does the view keep its size, accessible label, focus and position during loading? Check reduced motion, rapid navigation and language changes.
- Did the source artwork or encoding change? Compare affected sizes side by side, including transparency, shadows, fine lines and texture. Keep lossless output when in doubt. Follow the [reviewed snapshot procedure](scripts/macos/artwork-seed.md) for official components.

Run `node --test scripts/macos/deliver/artwork-routing.test.mjs` and the [focused Swift tests](scripts/macos/desktop-images.md#verify-a-change). When a protected view moves, update its routing check and test the replacement. Keep downloads and caches out of views.
