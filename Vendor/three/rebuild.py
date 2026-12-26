"""Rebuild the offline renderer from verified npm archives on macOS arm64."""
import base64
import hashlib
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile

here = Path(__file__).resolve().parent
output = here.parents[1] / "Sources/AidesDesktop/Resources/Canvas"
lock = json.loads((here / "three.lock.json").read_text())
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    for name in ("three", "esbuild"):
        entry = lock[name]
        package = root / (name + ".tgz")
        subprocess.run(["curl", "--fail", "--proto", "=https", "-o", package, entry["url"]], check=True)
        digest = base64.b64encode(hashlib.sha512(package.read_bytes()).digest()).decode()
        if "sha512-" + digest != entry["integrity"]:
            raise ValueError(name + " package integrity failure")
        destination = root / "node_modules" / name
        with tarfile.open(package) as archive:
            for member in archive:
                if not member.isfile() or not member.name.startswith("package/"):
                    continue
                path = (destination / member.name[len("package/"):]).resolve()
                path.relative_to(destination.resolve())
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(archive.extractfile(member).read())
    binary = root / "node_modules/esbuild/bin/esbuild"
    binary.chmod(0o700)
    (root / "entry.js").write_bytes((here / "entry.js").read_bytes())
    subprocess.run([binary, "entry.js", "--bundle", "--format=iife", "--global-name=THREE",
                    "--target=safari18", "--minify", "--supported:template-literal=false", "--outfile=Three.js"], cwd=root, check=True)
    for source, name in [(root / "Three.js", "Three.js"), (root / "node_modules/three/LICENSE", "Three-License.txt")]:
        data = source.read_bytes()
        if hashlib.sha256(data).hexdigest() != lock["sha256"][name]:
            raise ValueError(name + " output differs from lockfile")
        (output / name).write_bytes(data)
