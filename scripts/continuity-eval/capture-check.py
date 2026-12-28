"""Generate synthetic boundary cases or check their run.py export --capture-input output."""
import argparse
from pathlib import Path

from run import load, save


def cases(pairs):
    if pairs:
        # Even the full 512 pairs use less than 24,000 bytes.
        yield "pairs512", [[f"Line {i}.", "OK."] for i in range(512)], 511
        return
    for name, sizes, keep in (("exact", [4800] * 5, 5),
                              ("plusOne", [4801] + [4800] * 4, 4),
                              ("four", [6300] * 4, 4)):
        turns = []
        for i, size in enumerate(sizes):
            question = f"段落 {i}。"
            n = size - len(question.encode()) - 1
            turns.append([question, ("A leaf in the wind. " * size)[:n] + "."])
        yield name, turns, keep


def size(turns):
    return sum(len(text.encode()) for turn in turns for text in turn)


def check(result, expected):
    samples = result["samples"]
    index = {(s["id"], s["window"]): s for s in samples}
    if len(samples) != len(index) or set(index) != {(k, w) for k in expected for w in ("normal", "small")}:
        raise SystemExit("Missing, repeated or unexpected boundary cases.")
    for key, (turns, keep) in expected.items():
        count = len(turns) * 2
        for label in ("normal", "small"):
            fitted = index[key, label]["fittedInput"]
            history = fitted["history"]
            initial = index[key, "normal"]["fittedInput"]["history"]["initial"]
            entered = {m["offset"] for m in fitted["messages"] if "offset" in m}
            entered.update(r["offset"] for r in fitted["references"] if r["kind"] == "history")
            checks = dict(count=count, bytes=size(turns), eligible=list(range(count)),
                          recent=list(range(count - 2 * keep, count)), recentBytes=size(turns[-keep:]),
                          candidates=sorted(set(history["prepared"] + history["ranked"])),
                          initial=initial, entered=sorted(entered), trimmed=sorted(set(initial) - entered),
                          neverEntered=sorted(set(range(count)) - set(initial) - entered))
            for field, value in checks.items():
                if history[field] != value:
                    raise SystemExit(f"{key}/{label} unexpected history.{field}")
            window = result.get("initialWindow", 65536) if label == "normal" else 4096
            if fitted["budget"]["window"] != window:
                raise SystemExit(f"{key}/{label} wrong effective window")
            print(key, label, "recent pairs", keep, "entered messages", len(entered),
                  "trimmed on refit", len(history["trimmed"]))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pairs", action="store_true", help="Separate 512-pair test instead of the byte boundaries")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--make", type=Path)
    mode.add_argument("--check", type=Path)
    args = parser.parse_args()
    expected = {name: (turns, keep) for name, turns, keep in cases(args.pairs)}
    if args.make:
        save(args.make, [dict(id=k, turns=t, peer=True, ask="Reply briefly.") for k, (t, _) in expected.items()])
    else:
        check(load(args.check), expected)
