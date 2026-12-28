#!/usr/bin/env python3
"""Run synthetic draft requests on the existing offline, pinned MLX fixture."""
import argparse
import os
from pathlib import Path
import shutil
import tempfile

from run import HERE, isolated_repo, mlx_options, run_probe


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ["repo", "lock", "cases", "out", "mlx-dir", "mlx-metal"]:
        parser.add_argument("--" + flag, required=True, type=Path)
    parser.add_argument("--mlx-window", type=int)
    parser.add_argument("--archive-revision")
    args = parser.parse_args()
    repo, _ = isolated_repo(args)
    if not args.cases.is_file() or args.out.exists() or args.out.is_symlink():
        parser.error("Provide a synthetic JSONL input and an unused output path.")
    options = mlx_options(args, repo)
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="about-me-") as temp:
        work = Path(temp)
        shutil.copyfile(args.cases, work / "rows.jsonl")
        run_probe(args, repo, work, "OfflineAboutMeProbe", (HERE / "AboutMe.swift").read_text(), options)
        with (work / "receipts.jsonl").open("rb") as receipts, args.out.open("xb") as out:
            shutil.copyfileobj(receipts, out)


if __name__ == "__main__":
    main()
