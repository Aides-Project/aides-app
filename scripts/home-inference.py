#!/usr/bin/env python3
"""Run a synthetic Home benchmark with an isolated, offline model library."""
import argparse
import ctypes
import datetime
import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


def clone(source, dest):
    if source.is_symlink() or not source.is_dir() or (source / ".aides-ready").stat().st_size != 40:
        raise SystemExit("Expected a verified local model directory.")
    if any(path.is_symlink() or not path.is_file() for path in source.iterdir()):
        raise SystemExit("Keep only regular files in each isolated model directory.")
    # Use APFS clonefile to avoid copying gigabytes or touching the original cache.
    lib = ctypes.CDLL(None, use_errno=True)
    if lib.clonefile(os.fsencode(source), os.fsencode(dest), 1) != 0:
        raise OSError(ctypes.get_errno(), "A same-volume APFS clone is required")


def run(args, tmp):
    cache = tmp / "models"
    cache.mkdir()
    variants = [args.model]
    if args.foreground and args.foreground != args.model:
        if not args.competition:
            raise SystemExit("Use --foreground only with a competition arm.")
        variants.append(args.foreground)
    for model in variants:
        if not model.isascii() or not model.replace("-", "").replace(".", "").isalnum():
            raise SystemExit("Use an Aides catalog variant ID.")
        clone(args.models / model, cache / model)
    source, output = tmp / "cases.jsonl", tmp / "results.jsonl"
    shutil.copyfile(args.input, source)
    env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(tmp), TMPDIR=str(tmp),
               CFFIXED_USER_HOME=str(tmp), HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1",
               AIDES_MODEL_CACHE_DIR=str(cache), AIDES_HOME_MODEL=args.model,
               AIDES_HOME_INPUT=str(source), AIDES_HOME_OUTPUT=str(output))
    if args.competition:
        env["AIDES_HOME_COMPETITION"] = args.competition
        if args.foreground:
            env["AIDES_HOME_FOREGROUND_MODEL"] = args.foreground
    with args.lock.open("a") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        print("MLX acquired", datetime.datetime.now().astimezone().isoformat(), flush=True)
        subprocess.run(["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)",
                        str(args.binary.resolve(strict=True)), "benchmark-home-inference"],
                       env=env, cwd=tmp, check=True, timeout=args.timeout)
    print("MLX released", datetime.datetime.now().astimezone().isoformat(), flush=True)
    with open(args.output, "xb", opener=lambda path, flags: os.open(path, flags, 0o600)) as target:
        target.write(output.read_bytes())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("binary", "models", "input", "output", "lock"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--model", required=True)
    parser.add_argument("--competition", choices=["soloCold", "cold", "soloHot", "hot", "prefill"])
    parser.add_argument("--foreground")
    parser.add_argument("--timeout", type=int, default=300)
    args = parser.parse_args()
    if args.output.exists() or not args.input.is_file() or args.input.stat().st_size > 8_388_608:
        parser.error("Use a synthetic JSONL input up to 8 MiB and a new output file.")
    with tempfile.TemporaryDirectory(prefix="aides-home-mlx-") as tmp:
        run(args, Path(tmp).resolve(strict=True))
