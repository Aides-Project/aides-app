"""Accept only the one development disk image for this run. Never execute it here."""

import hashlib
import json
import os
import re
import shutil
import tempfile
import urllib.request
import urllib.parse
import zipfile
from pathlib import Path


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def require(condition):
    if not condition:
        raise ValueError("Unexpected Studio artifact")


def validate(ticket, sha, request):
    require(ticket["source"] == sha and ticket["request"] == request and ticket["repo"] == 1508563863)
    require(re.fullmatch("sha256:[0-9a-f]{64}", ticket["digest"]))
    require(0 < ticket["size"] <= 512 * 1024 * 1024)
    target = urllib.parse.urlsplit(ticket["url"])
    require(
        target.scheme == "https" and re.fullmatch(r"[a-z0-9]+\.blob\.core\.windows\.net", target.netloc)
    )
    require(urllib.parse.parse_qs(target.query).get("sp") == ["r"])


def unpack(file, ticket, out):
    file.seek(0)
    digest = hashlib.sha256()
    while chunk := file.read(1024 * 1024):
        digest.update(chunk)
    require(file.tell() == ticket["size"] and "sha256:" + digest.hexdigest() == ticket["digest"])
    with zipfile.ZipFile(file) as z:
        (entry,) = z.infolist()
        require(re.fullmatch(r"Aides-[0-9]+\.[0-9]+\.[0-9]+-arm64-development\.dmg", entry.filename))
        require(0 < entry.file_size <= 512 * 1024 * 1024)
        out.mkdir()
        with z.open(entry) as source, (out / entry.filename).open("xb") as dest:
            shutil.copyfileobj(source, dest)


if __name__ == "__main__":
    try:
        ticket = json.loads(os.environ.pop("STUDIO_TICKET"))
        validate(ticket, os.environ["GITHUB_SHA"], os.environ["GITHUB_RUN_ID"])
        with tempfile.TemporaryFile() as file:
            with urllib.request.build_opener(NoRedirect).open(ticket["url"], timeout=120) as res:
                require(res.status == 200 and int(res.headers["Content-Length"]) == ticket["size"])
                shutil.copyfileobj(res, file)
            unpack(file, ticket, Path("studio-dist"))
        print(
            "Verified the private Studio run", ticket["run"], "and development artifact", ticket["artifact"]
        )
    except Exception:
        raise SystemExit("Studio transfer failed or expired. Rerun with hosted macOS.") from None
