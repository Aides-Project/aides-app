#!/usr/bin/env python3
"""Run synthetic draft requests on the existing offline, pinned MLX fixture."""
import argparse
import os
from pathlib import Path
import shutil
import tempfile

import compiled_probe

from run import HERE, isolated_repo, mlx_options, run_probe


def write_private(source, destination):
    # Even a pre-existing symlink must fail, never follow or replace it.
    with source.open("rb") as incoming:
        fd = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "wb") as output:
            shutil.copyfileobj(incoming, output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    compiled_probe.options(parser)
    for flag in ["repo", "lock", "cases", "out", "mlx-dir", "mlx-metal"]:
        parser.add_argument("--" + flag, required=True, type=Path)
    parser.add_argument("--mlx-window", type=int)
    parser.add_argument("--finals", type=Path, help="Optional new private file for verified synthetic chat answers")
    parser.add_argument("--archive-revision")
    args = parser.parse_args()
    repo, _ = isolated_repo(args)
    if not args.cases.is_file() or args.out.exists() or args.out.is_symlink():
        parser.error("Provide a synthetic JSONL input and an unused output path.")
    if args.finals is not None:
        if (args.finals.is_symlink() or args.finals.exists() or not args.finals.parent.is_dir()
                or args.finals.resolve() == args.out.resolve()):
            parser.error("Choose a separate unused file for final answers.")
    options = mlx_options(args, repo)
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="about-me-") as temp:
        work = Path(temp)
        shutil.copyfile(args.cases, work / "rows.jsonl")
        src = (HERE / "AboutMe.swift").read_text()
        src = src.replace("__EXPORT_FINALS__", "true" if args.finals is not None else "false")
        run_probe(args, repo, work, "OfflineAboutMeProbe", src, options)
        if args.prepare_probe:
            return
        write_private(work / "receipts.jsonl", args.out)
        if args.finals is not None:
            write_private(work / "finals.jsonl", args.finals)


if __name__ == "__main__":
    main()
