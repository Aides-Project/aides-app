# Native artwork replay

Build the macOS Debug test products once with SwiftPM, with the matching reviewed artwork bundle. Run this tool from a checkout with no spaces in its path. The SwiftPM Debug link list supplies the real desktop modules. The recorder uses the same signed-snapshot test host as the desktop tests. It does not open a visible window, use live credentials, contact a server or install components.

```sh
export AIDES_ENABLE_MLX=0
swift test --no-parallel --filter CenterMediaTests
export SIGNED=/absolute/path/to/signed-v2.json
export FEED=/absolute/path/to/static-root
export OUT="$(mktemp -d)/seed"
scripts/macos/artwork-replay/run.sh
python3 scripts/macos/artwork-replay/analyze.py "$OUT"
```

The static root contains both `component-center/v1` and `component-artwork/v1`. Use an unused output directory. Optional `BUILD` selects another checkout's matching SwiftPM `.build`. The script uses three separate processes by default. Set `TRIALS` to change the count. The analyzer needs Pillow.

- `SCENARIO=seed` uses the reviewed built-in assets with delayed display documents and update checks. Compare the first authenticated content against the stable screen.
- `offline` rejects presentation requests after the authenticated catalog arrives. The test host still answers catalog and update requests.
- `empty` disables bundle and disk with no prior display layout. A fresh catalog should stay in its initial order even after the delayed index arrives.
- `disk` disables the bundle, loads only an authorized layout before capture, and shares a disposable disk cache across the separate processes. Compare the first and subsequent trials.
- `png` uses the same preauthorized layout with an older PNG-only host, no bundle and no disk.

Every trial includes open, detail, return, close and reopen, Chinese to English and a simulated update notice. Desktop size is 1160 × 780 points. The target sampling interval is 33 ms and may increase during slow frames. The directory stores only changing images. Each row in `timeline-*.csv` starts with a record type.

- F records phase, start and end ms, language, catalog presence, feature, topic count, daily IDs, offset, pixel hash prefix, frame file and backing scale.
- S records phase, request start ms, operation and public digest. R records original phase, response ms, action, kind, language, component, asset, scale, raw image bytes (−1 on failure) and digest.
- I records phase, ms, authorized public image event, component, asset, scale, format, byte count and digest. A successful decode may have a separate source event. A peek counts only synchronous hits.
- N records the update notice and M records peak resident bytes, then the scenario, successful decodes and image request count.

In `metrics.csv`, the final column tracks matching regions over time, ordered as banner, monochrome icon, three left and three right row icons, and three illustrations. Detail uses the color icon then banner. Verify crops against screenshots before interpreting counts. Catalog presence does not guarantee that an AppKit layout pass has finished. A late text or appearance change can also change a crop. The tool quantifies these observations and does not grade visual quality. Real paired HTTP coverage belongs to `CenterPairTests`.
