# Offline Three.js renderer

The desktop app ships an MIT-licensed subset of Three.js 0.180.0. Its entry
point exports only the built-in classes used by the trusted scene renderer.
The runtime and the app build never fetch dependencies. The license travels
with the bundle. The Swift loader checks both files before rendering.

For maintenance on an arm64 Mac, run `python3 Vendor/three/rebuild.py` from
the checkout. It verifies the pinned npm tarballs before extracting into a
temporary directory, uses esbuild there without npm install scripts, and
compares each output against the lock before copying it. The revision IDs
are the npm gitHead fields. To upgrade, review the upstream changes and the
local scene budgets, then update the lock, Swift loader pins, document
manifest and renderer revision check together. The runtime script
CanvasScene.js is separately maintained and pinned in Swift.
