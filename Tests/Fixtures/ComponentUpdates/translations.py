"""Rebuild small, synthetic v1 archive fixtures using only the standard library."""
import json
from pathlib import Path
from zipfile import ZipFile, ZipInfo


class Entry(ZipInfo):
    def _encodeFilenameFlags(self):
        return self.filename.encode("utf-8"), 0x800


for version, title in [("1.0.0", "Draft"), ("1.0.1", "Manuscript"), ("1.0.2", "Manuscript")]:
    manifest = dict(schemaVersion=1, id="writing", name="Writing", version=version,
                    minAidesVersion="0.7.0", license="MIT",
                    views=[dict(id="example", name="Draft", entry="views/example.json")])
    layout = [dict(type="text", text="Original" if version != "1.0.2" else "Changed definition")]
    files = {"component.json": manifest, "locales/en.json": {"draft.title": title},
             "views/example.json": dict(presentationVersion=3, title="@l10n:draft.title", layout=layout)}
    if version != "1.0.0":
        files["locales/zh-Hans.json"] = {"draft.title": "手稿"}
    with ZipFile(Path(__file__).with_name(f"localized-{version}.zip"), "w") as archive:
        for path, payload in sorted(files.items()):
            entry = Entry(path)
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            archive.writestr(entry, json.dumps(payload, ensure_ascii=False, sort_keys=True))
