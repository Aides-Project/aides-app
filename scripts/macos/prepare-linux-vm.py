#!/usr/bin/env python3
"""Optional offline test bundle assets. No daemon install, guest network or automatic downloads."""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import tarfile
import tempfile
from urllib.parse import urlparse
from urllib.request import build_opener, HTTPRedirectHandler, Request

KATA = "https://github.com/kata-containers/kata-containers/releases/download/3.17.0/kata-static-3.17.0-arm64.tar.xz"
MEMBER = "./opt/kata/share/kata-containers/vmlinux-6.12.28-153"
DIGESTS = {
    "kata.tar.xz": (290581648, "647c7612e6edf789d5e14698c48c99d8bac15ad139ffaa1c8bb7d229f748d181"),
    "kernel": (14750208, "67bac9f416af4cdc9b151e4ba4962d6515e0ad7acc53816761cf964aa6af6ea0"),
    "init.tgz": (64409853, "547a10bddc535c2eca7eb974f6e80cabde331f998fc72b53ef62ad9ea49febb4"),
    "alpine.tgz": (4138069, "6b59a28fa20117e6048ad0616b8d8c901877ef15ff4c7f18db04e4f01f43bc39"),
}


class HTTPSRedirect(HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, url):
        if urlparse(url).scheme != "https":
            raise ValueError("Asset delivery requires HTTPS")
        redirected = super().redirect_request(request, fp, code, message, headers, url)
        if redirected:
            redirected.remove_header("Authorization")
        return redirected


def verify(path):
    size, digest = DIGESTS[path.name]
    if path.is_symlink() or not path.is_file() or path.stat().st_size != size:
        raise ValueError("Invalid asset " + path.name)
    sha = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            sha.update(block)
    if sha.hexdigest() != digest:
        raise ValueError("Unexpected SHA-256 for " + path.name)


def download(directory, name, registry=None, repository=None):
    client = build_opener(HTTPSRedirect)
    size, digest = DIGESTS[name]
    headers = {}
    url = KATA
    if registry:
        auth = ("https://ghcr.io/token?service=ghcr.io" if registry == "ghcr.io" else
                "https://auth.docker.io/token?service=registry.docker.io")
        with client.open(f"{auth}&scope=repository:{repository}:pull", timeout=30) as response:
            headers["Authorization"] = "Bearer " + json.load(response)["token"]
        url = f"https://{registry}/v2/{repository}/blobs/sha256:{digest}"
    target = directory / name
    with client.open(Request(url, headers=headers), timeout=120) as response, target.open("xb") as output:
        for block in iter(lambda: response.read(1024 * 1024), b""):
            if output.tell() + len(block) > size:
                raise ValueError("Oversized " + name)
            output.write(block)
    verify(target)
    return target


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--verify", type=Path)
    mode.add_argument("--approve-download", type=Path, metavar="NEW_DIRECTORY")
    args = parser.parse_args()
    if args.verify:
        for name in ["kernel", "init.tgz", "alpine.tgz"]:
            verify(args.verify / name)
        return

    print("Optional Linux VM for isolated script checks, with no external network or direct host mounts.")
    print("Downloads 359.2 MB into an independent staging directory.")
    print("Kata 3.17.0 arm64 archive 290.6 MB, Apple vminit 0.60.0 64.4 MB, Alpine 3.22.2 arm64 4.1 MB.")
    if not args.approve_download:
        print("After approval use --approve-download NEW_DIRECTORY. No files downloaded.")
        return

    target = args.approve_download
    if target.exists() or target.is_symlink():
        raise FileExistsError("Use a new staging directory")
    with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        stage = Path(tmp)
        kernel = download(stage, "kata.tar.xz")
        with tarfile.open(kernel, "r|xz") as source:
            for member in source:
                if member.name == MEMBER and member.isfile() and member.size == DIGESTS["kernel"][0]:
                    with source.extractfile(member) as data, (stage / "kernel").open("xb") as output:
                        shutil.copyfileobj(data, output)
                    break
        verify(stage / "kernel")
        download(stage, "init.tgz", "ghcr.io", "apple/containerization/vminit")
        download(stage, "alpine.tgz", "registry-1.docker.io", "library/alpine")
        target.mkdir(mode=0o700)
        for name in ["kernel", "init.tgz", "alpine.tgz"]:
            (stage / name).rename(target / name)


if __name__ == "__main__":
    main()
