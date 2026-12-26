"""Compare consecutive frame regions and summarize public image transport.

Each bit means that a region matches its final pixels. Review the images as
well: a stable empty placeholder could also match itself. Coordinates assume
the 1160 × 780 default native layout, which must be checked after UI changes.
"""
import csv
import sys
from collections import Counter
from hashlib import sha256
from pathlib import Path
from statistics import median

from PIL import Image


PHASES = ("open", "detail", "back", "reopen", "language", "notice")
CARDS = [(709, 89, 1098, 246), (298, 102, 320, 123)] + [
    (x, y, x + 44, y + 44) for x in (264, 714) for y in (353, 425, 497)
] + [(x, 623, x + 90, 717) for x in (440, 731, 1020)]
DETAIL = [(264, 74, 332, 142), (640, 241, 1116, 461)]
FIELDS = ("sample phase first_catalog stable_crops mismatch_ms layout_changes "
          "images payload_bytes failed_images peek disk bundle network decode "
          "duplicate_decodes samples distinct_frames ms:final_pixel_matches").split()


def regions(path, boxes):
    with Image.open(path) as image:
        assert image.size == (1160, 780)
        rgb = image.convert("RGB")
        return [sha256(rgb.crop(box).tobytes()).digest() for box in boxes]


def analyze(timeline):
    trial = int(timeline.stem.split("-")[1])
    root = timeline.parent / f"frames-{trial}"
    with timeline.open() as stream:
        lines = list(csv.reader(stream))
    previous = set()
    for phase in PHASES:
        frames = [line for line in lines if line[:2] == ["F", phase]]
        requests = [line for line in lines if line[:2] == ["R", phase] and line[4] in ("asset", "artworkAsset")]
        events = [line for line in lines if line[:2] == ["I", phase]]
        delivered = [int(line[9]) for line in requests if int(line[9]) > 0]
        counts = Counter(line[3] for line in events)
        duplicates = 0
        for line in events:
            if line[3] == "decode":
                duplicates += line[9] in previous
                previous.add(line[9])
        boxes = DETAIL if phase == "detail" else CARDS
        first = next(line for line in frames if line[5] == "1")
        final = regions(root / frames[-1][11], boxes)
        cache, changes, layouts = {}, [], []
        mismatch = 0
        prior = None
        for frame in frames:
            if frame[11] not in cache:
                bits = regions(root / frame[11], boxes)
                cache[frame[11]] = "".join("1" if a == b else "0" for a, b in zip(bits, final))
            state = cache[frame[11]]
            tick = int(frame[2])
            if not changes or changes[-1][1] != state:
                changes.append((tick, state))
            if frame[5] != "1":
                continue
            if not layouts or layouts[-1] != frame[6:9]:
                layouts.append(frame[6:9])
            if prior is not None and "0" in prior[1]:
                mismatch += tick - prior[0]
            prior = (tick, state)
        yield [trial, phase, int(first[2]), changes[-1][0], mismatch, len(layouts) - 1,
               len(delivered), sum(delivered), len(requests) - len(delivered),
               *[counts[key] for key in ("peek", "disk", "bundle", "network", "decode")],
               duplicates, len(frames), len(cache), " ".join(f"{t}:{b}" for t, b in changes)]


def main(folder):
    samples = [row for log in sorted(folder.glob("timeline-*.csv")) for row in analyze(log)]
    if not samples:
        raise ValueError("No recorded trials")
    with (folder / "metrics.csv").open("w", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(FIELDS)
        writer.writerows(samples)
    for phase in PHASES:
        rows = [row for row in samples if row[1] == phase]
        print(phase, "n =", len(rows), "median/max", *[
            f"{key}={median(values)}/{max(values)}"
            for key, values in zip(FIELDS[2:-1], list(zip(*rows))[2:-1])
        ])


if __name__ == "__main__":
    main(Path(sys.argv[1]))
