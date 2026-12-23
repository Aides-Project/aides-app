#!/usr/bin/env python3
"""Test isolated App Server and two desktop bridge loops over loopback HTTPS."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path
import json
import runpy
import sys
import tempfile

helpers = runpy.run_path(str(Path(__file__).with_name("test-paired-oauth.py")))


def exercise(products, root):
    with helpers["worker"](products, root, "AidesServerTests.PairedAppleHost/testServe",
                           "AIDES_APPLE_PIPE", {}) as (host, _):
        settings = json.loads(host.readline())
        with helpers["https_proxy"](root, settings["port"]) as proxy, ExitStack() as stack:
            peers = [stack.enter_context(helpers["desktop"](products, root, proxy)) for _ in range(2)]
            for peer, code in zip(peers, settings["invites"]):
                peer.pair(code, "Desktop")
                assert peer.workspace == settings["workspace"]
            assert peers[0].pid != peers[1].pid and peers[0].id != peers[1].id
            with ThreadPoolExecutor(max_workers=2) as pool:
                futures = [pool.submit(peer.ask, "apple", workspace=peer.workspace) for peer in peers]
                host.write(json.dumps([peer.id for peer in peers]).encode() + b"\n")
                assert host.readline() == b"ok\n"
                assert [f.result() for f in futures] == ["create", "list"]
            for peer in peers:
                assert peer.ask("stopApple") is True
        host.write(b"1")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        exercise(Path(sys.argv[1]).resolve(), Path(directory))
    print("Two paired desktop sessions completed concurrent synthetic Apple operations over HTTPS.")
