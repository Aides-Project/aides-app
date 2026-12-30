#!/usr/bin/env python3
"""Hand one synthetic Responses turn to a fixed public target or a deny-network control."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import tempfile

from dialogue_probe import cpu_runner, read, unique_keys
from fixed_pty import respond


def run(args, cpu):
    binary = cpu.verified_binary(args.bundle, args.sha256)
    command = cpu.command(binary)
    command[command.index("--filter") + 1] = "AgentPublicFrameTests/fixedFrames"
    mode = "revoke" if args.offline_revoke else "invalid" if args.offline_invalid else "synthetic" if args.offline_synthetic else "live"
    target = args.confirm_public or args.offline_revoke or args.offline_invalid or args.offline_synthetic
    if mode == "live":
        if not args.confirm_public:
            raise SystemExit("Missing fixed public target confirmation.")
        # Preserve the standard wrapper and narrow this opt-in process to HTTPS.
        # Swift independently pins the one allowed URL before DNS and denies redirects.
        command[command.index("-p") + 1] = (
            '(version 1)(allow default)(deny network*)'
            '(allow network-outbound (literal "/private/var/run/mDNSResponder"))'
            '(allow network-outbound (remote tcp "*:443"))'
        )
    args.out.mkdir(mode=0o700)
    cpu.check_private(args.out.lstat(), stat.S_IFDIR | 0o700)
    with tempfile.TemporaryDirectory(prefix="aides-public-", dir=cpu.PRIVATE) as tmp:
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=tmp, CFFIXED_USER_HOME=tmp,
                   TMPDIR=tmp + "/", LANG="en_US.UTF-8", GIT_ALLOW_PROTOCOL="file", GIT_NO_LAZY_FETCH="1",
                   AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0", AIDES_FIXED_PUBLIC="public-v1",
                   AIDES_FIXED_PUBLIC_TEST_HASH=args.sha256, AIDES_FIXED_PUBLIC_DIR=str(args.out),
                   AIDES_FIXED_PUBLIC_MODE=mode, AIDES_FIXED_PUBLIC_TARGET=target)
        if args.fixed_response:
            env["AIDES_FIXED_PUBLIC_REPLY"] = "fixed"
        child = subprocess.Popen(command, cwd=cpu.REPO, env=env, start_new_session=True, stdin=subprocess.DEVNULL)
        try:
            if child.wait() != 0:
                raise SystemExit("Fixed public receiver failed.")
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait()
    result = json.loads(read(args.out / "result.json", 262144), object_pairs_hook=unique_keys)
    frames, responses = result["frames"], result["responses"]
    if not 1 <= len(frames) <= 2 or len(frames) != len(responses):
        raise SystemExit("Missing frame. Inspect the private result.")
    for i, (req, res) in enumerate(zip(frames, responses)):
        body = read(args.out / f"{i:02d}.request.json", 2 * 1024 * 1024)
        reply = json.loads(read(args.out / f"{i:02d}.proposal.json", 131072), object_pairs_hook=unique_keys)
        if sha256(body).hexdigest() != req or reply["requestSHA256"] != req or sha256(reply["text"].encode()).hexdigest() != res:
            raise SystemExit("A frame changed during handoff.")
    summary = {k: result[k] for k in ("status", "proposed", "exactCall", "blocked", "revoked", "toolEntries",
                                      "actions", "fetches", "writeApprovals", "received", "inputTokens", "outputTokens")}
    if result["fixedResponse"] != args.fixed_response:
        raise SystemExit("Receiver mode mismatch.")
    summary.update(stage=result["stage"], fixedResponse=result["fixedResponse"], mode=mode, target=target, frames=len(frames), httpStatus=result.get("httpStatus"))
    print(json.dumps(summary, sort_keys=True))
    if mode in ("invalid", "revoke"):
        stopped = (result["proposed"] and len(frames) == 1 and
                   result["actions"] == result["fetches"] == result["writeApprovals"] == 0)
        if mode == "revoke":
            stopped = stopped and result["exactCall"] and result["revoked"] and result["toolEntries"] == 0
        else:
            stopped = stopped and not result["exactCall"]
        if not stopped:
            raise SystemExit(1)
        return
    receipt = result.get("receipt", {})
    evidence = (isinstance(receipt.get("links"), list) and receipt.get("query") == "open source search engine"
                if target == "mwmbl" else
                receipt.get("url") == "https://example.org/" and receipt.get("offset") == 0 and bool(receipt.get("text")))
    if mode == "synthetic":
        expected = "Synthetic search sample." if target == "mwmbl" else "Synthetic page sample."
        if not (result["status"] == "completed" and result["exactCall"] and not result["blocked"]
                and result["toolEntries"] == result["actions"] == 1 and result["fetches"] == result["writeApprovals"] == 0
                and evidence and expected in json.dumps(receipt) and "error" not in receipt and result.get("answer")
                and result["received"] == result["calls"] == len(frames) == 2):
            raise SystemExit(1)
        return
    if not (result["status"] == "completed" and result["exactCall"] and not result["blocked"]
            and result["toolEntries"] == result["actions"] == result["fetches"] == result["writeApprovals"] == 1
            and result.get("httpStatus") == 200 and evidence and "error" not in receipt and result.get("answer")
            and result["received"] == result["calls"] == len(frames) == 2):
        raise SystemExit(1)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    modes = parser.add_subparsers(required=True)
    start = modes.add_parser("run", allow_abbrev=False)
    start.set_defaults(action=run)
    choices = start.add_mutually_exclusive_group(required=True)
    choices.add_argument("--confirm-public", choices=["mwmbl", "example"], help="Allow one fixed, real anonymous GET.")
    choices.add_argument("--offline-synthetic", choices=["mwmbl", "example"], help="Verify the entire handoff with fixed offline bytes.")
    choices.add_argument("--offline-invalid", choices=["mwmbl", "example"], help="Expect an incorrect proposal, no network.")
    choices.add_argument("--offline-revoke", choices=["mwmbl", "example"], help="Revoke after proposal, no network.")
    start.add_argument("--fixed-response", action="store_true", help="Use built-in synthetic Responses replies for both frames.")
    start.add_argument("--bundle", type=Path, required=True)
    start.add_argument("--sha256", required=True)
    handoff = modes.add_parser("respond", allow_abbrev=False)
    handoff.set_defaults(action=respond)
    handoff.add_argument("--step", type=int, choices=(0, 1), required=True)
    handoff.add_argument("--request-sha256", required=True)
    handoff.add_argument("--response-file", type=Path, required=True)
    for mode in (start, handoff):
        mode.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    if getattr(args, "fixed_response", False) and args.offline_invalid:
        parser.error("The intentionally mismatched case needs an independent proposal.")
    cpu = cpu_runner()
    if args.out.parent != cpu.PRIVATE or not re.fullmatch(r"aides-fixed-public-[a-zA-Z0-9_-]{8,64}", args.out.name):
        raise SystemExit("Use /private/tmp/aides-fixed-public- followed by 8–64 letters, digits, underscores or dashes.")
    args.action(args, cpu)


if __name__ == "__main__":
    def stop(signum, frame):
        raise SystemExit(128 + signum)

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    try:
        main()
    except (OSError, ValueError, KeyError):
        raise SystemExit("Invalid or missing private receiver file.") from None
