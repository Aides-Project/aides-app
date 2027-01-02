"""Offline relay tests. No Swift, model, component mirror or live host."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
from hashlib import sha256
from io import BytesIO, StringIO
import json
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
from unittest import TestCase, main, mock
from uuid import uuid4

import subagents as relay


def write(path, data):
    path.write_bytes(data)
    path.chmod(0o600)


class SubagentRelay(TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=relay.home.PRIVATE, prefix=relay.PREFIX)
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.steps = [self.step(n) for n in (1, 2)]

    def step(self, n):
        path = self.root / f"step-{n}-{str(uuid4()).upper()}"
        path.mkdir(mode=0o700)
        write(path / "progress.json", b'{"events":[]}')
        write(path / "request.json", json.dumps(dict(input=[n])).encode())
        return path

    def test_reverse_order_exact_utf8_and_fail(self):
        first, second = self.steps
        raw = "  乙 e\u0301\r\n🙂\n".encode()
        self.assertEqual(relay.submit(second, raw), sha256(raw).hexdigest())
        self.assertEqual((second / "response.txt").read_bytes(), raw)
        self.assertEqual((second / "response.txt").stat().st_mode & 0o777, 0o600)
        self.assertFalse((first / "response.txt").exists())
        relay.submit(first)
        self.assertEqual((first / "failure.txt").read_bytes(), b"fail")
        with self.assertRaises(SystemExit):
            relay.submit(second)
        with self.assertRaises(SystemExit):
            relay.submit(first, raw)

    def api_step(self, path):
        request = dict(model="gpt-6.3-astra", instructions="Check.", store=False, max_output_tokens=384,
                       input=[dict(role="user", content=[dict(type="input_text", text="Check the two figures.")])])
        body = json.dumps(request, separators=(",", ":")).encode()
        write(path / "request.json", body)
        return body

    def test_api_raw_cli_keeps_original_bytes_and_declines_duplicate_submissions(self):
        step, subscription = self.steps
        self.api_step(step)
        args = ["subagents.py", "answer", str(step), "--raw"]
        data = b' \r\n{"status":"completed", "output":[],"metadata":"' + b"x" * 100000 + b'"}\r\n'
        output = StringIO()
        with mock.patch.object(relay.sys, "argv", args), mock.patch.object(relay.os, "umask"), \
             mock.patch.object(relay.sys, "stdin", SimpleNamespace(buffer=BytesIO(data))), redirect_stdout(output):
            relay.main()
        self.assertEqual(output.getvalue().strip(), "RESPONSE_SHA256 " + sha256(data).hexdigest())
        self.assertEqual((step / "response.json").read_bytes(), data)
        self.assertEqual((step / "response.json").stat().st_mode & 0o777, 0o600)
        for method in (lambda: relay.submit(step, b"replace"), lambda: relay.submit(step),
                       lambda: relay.submit(subscription, data, raw=True)):
            with self.assertRaises(SystemExit):
                method()
        self.assertFalse((subscription / "submitting").exists())

    def test_api_wrong_route_and_invalid_responses_never_publish(self):
        step = self.steps[0]
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        output = StringIO()
        with redirect_stdout(output), self.assertRaises(SystemExit):
            relay.monitor(child, self.root, 10, True, api=True)
        self.assertEqual(output.getvalue(), "")
        request = json.loads(self.api_step(step))
        current = {k: v for k, v in request.items() if k != "max_output_tokens"}
        relay.require_api_request(json.dumps(current).encode())
        for delta in [dict(stream=True), dict(reasoning={}), dict(max_output_tokens=None),
                      dict(max_output_tokens=15), dict(max_output_tokens=131073)]:
            with self.assertRaises(SystemExit):
                relay.require_api_request(json.dumps(dict(current, **delta)).encode())
        for delta in [dict(model="gpt-example"), dict(store=True), dict(headers={}), dict(max_output_tokens=True),
                      dict(max_output_tokens=0), dict(stream=True), dict(reasoning={}), dict(input=[]),
                      dict(input=[dict(role="assistant", content="not a fixture")]),
                      dict(input=[dict(role="user", content=[{"type": "output_text", "text": "no"}])])]:
            with self.assertRaises(SystemExit):
                relay.require_api_request(json.dumps(dict(request, **delta)).encode())
        for bad in [b'{"status":"completed","headers":{}}', b'{"status":"completed","Authorization":"Fake"}',
                    b'{"status":"failed","status":"completed"}', b'{"status":"failed","usage":NaN}',
                    b"[]", b"\xff", b"null", b"{}", b'{"status":"failed"}{}', b"a" * (relay.RAW_LIMIT + 1)]:
            with self.assertRaises(SystemExit):
                relay.submit(step, bad, raw=True)
        self.assertFalse((step / "submitting").exists())

    def test_invalid_usage_declined_before_publication(self):
        step = self.steps[0]
        self.api_step(step)
        def body(usage):
            return json.dumps(dict(status="completed", usage=usage)).encode()
        for field in ("input_tokens", "output_tokens", "reasoning_tokens"):
            for value in (True, -1, 0.5, 2**31, None):
                usage = dict(input_tokens=1, output_tokens=2)
                if field == "reasoning_tokens":
                    usage["output_tokens_details"] = {field: value}
                else:
                    usage[field] = value
                with self.assertRaises(SystemExit):
                    relay.submit(step, body(usage), raw=True)
        for bad in [{}, [], False, dict(input_tokens=1), dict(input_tokens=1, output_tokens=2, output_tokens_details=[])]:
            with self.assertRaises(SystemExit):
                relay.submit(step, body(bad), raw=True)
        self.assertFalse((step / "submitting").exists())
        good = body(dict(input_tokens=2**31-1, output_tokens=0))
        self.assertEqual(relay.submit(step, good, raw=True), sha256(good).hexdigest())

    def test_modes_verified_before_first_step_and_again_on_summary(self):
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        summary = self.report()
        mode = dict(realtime=True, noLookup=True)
        for invalid in (None, {}, dict(realtime=True), dict(realtime=1, noLookup=True),
                        dict(realtime=False, noLookup=True), dict(mode, other=True)):
            if invalid is not None:
                write(self.root / "mode.json", json.dumps(invalid).encode())
            output = StringIO()
            with redirect_stdout(output), self.assertRaises(relay.Diagnostic) as err:
                relay.monitor(child, self.root, 3, True, realtime=True, no_lookup=True)
            self.assertEqual(err.exception.fields, dict(kind="modeUnsupported"))
            self.assertEqual(output.getvalue(), "")
        write(self.root / "mode.json", json.dumps(mode).encode())
        with redirect_stdout(StringIO()), self.assertRaisesRegex(SystemExit, "clock"):
            relay.monitor(child, self.root, 3, False, realtime=True, no_lookup=True)
        for realtime, lookup in ((False, False), (True, False), (False, True), (True, True)):
            mode = dict(realtime=realtime, noLookup=lookup)
            summary.update(mode)
            write(self.root / "mode.json", json.dumps(mode).encode())
            write(self.root / "summary.json", json.dumps(summary).encode())
            with redirect_stdout(StringIO()):
                actual = relay.monitor(child, self.root, 3, True, realtime=realtime, no_lookup=lookup)
            self.assertEqual(actual, summary)

    def test_no_lookup_implies_none_and_preserves_solo(self):
        argv = ["subagents.py", "run", "--bundle", "/fixture", "--sha256", "f"*64,
                "--question", "Calculate 3+4.", "--repos", str(self.root), "--no-lookup"]
        for grants in ("both", "tasks", "notes"):
            with mock.patch.object(relay.sys, "argv", argv + ["--grants", grants]), \
                 mock.patch.object(relay.os, "umask"), mock.patch.object(relay, "run") as run, \
                 mock.patch.object(relay.sys, "stderr", StringIO()), self.assertRaises(SystemExit):
                relay.main()
            run.assert_not_called()
        for extra in ([], ["--realtime", "--api", "--solo", "--grants", "none"]):
            solo = "--solo" in extra
            with mock.patch.object(relay.sys, "argv", argv + extra), mock.patch.object(relay.os, "umask"), \
                 mock.patch.object(relay.home, "verified_binary", return_value="dummy"), \
                 mock.patch.object(relay.shutil, "which", return_value="/fixture/node"), \
                 mock.patch.object(relay.subprocess, "run"), \
                 mock.patch.object(relay.subprocess, "Popen") as launch, \
                 mock.patch.object(relay, "monitor", return_value=dict(grants="none", solo=solo)) as monitor, \
                 redirect_stdout(StringIO()):
                relay.main()
            env = launch.call_args.kwargs["env"]
            self.assertEqual(env["AIDES_SUBAGENT_NO_LOOKUP"], "1")
            self.assertEqual(env["AIDES_SUBAGENT_GRANTS"], "none")
            self.assertEqual(env["AIDES_SUBAGENT_SOLO"], str(int(solo)))
            self.assertEqual(env.get("AIDES_SUBAGENT_REALTIME"), "1" if "--realtime" in extra else None)
            self.assertEqual(monitor.call_args.kwargs, dict(no_lookup=True, api="--api" in extra,
                                                          realtime="--realtime" in extra))

    def test_cancelled_frame_cannot_claim_provider_tokens_or_a_late_submission(self):
        first, second = self.steps
        self.api_step(first)
        original = os.rename
        def race(*args, **kwargs):
            write(first / "finished.txt", b"cancelled")
            original(*args, **kwargs)
        with mock.patch.object(os, "rename", side_effect=race), self.assertRaisesRegex(SystemExit, "closed"):
            relay.submit(first, b'{"status":"completed"}', raw=True)
        write(second / "finished.txt", b"timeout")
        for step in (first, second):
            with self.assertRaisesRegex(SystemExit, "closed"):
                relay.submit(step, b"too late")
        digest = sha256((first / "request.json").read_bytes()).hexdigest()
        row = dict(name=first.name, status="cancelled", requestSHA256=digest)
        with relay.directory(self.root) as root:
            relay.verify_frames(root, {first.name: digest}, [row])
            for bogus in (dict(providerStatus="completed"), dict(outputTokens=1), dict(responseFormat="json")):
                with self.assertRaisesRegex(SystemExit, "cancelled"):
                    relay.verify_frames(root, {first.name: digest}, [dict(row, **bogus)])

    def test_raw_status_and_usage_checked_independently_for_overlapping_requests(self):
        frames = []
        for n, step in enumerate(reversed(self.steps)):
            request = self.api_step(step)
            status = "incomplete" if n else "completed"
            details = dict(reason="max_output_tokens") if n else None
            usage = dict(input_tokens=n+2, output_tokens=n+3, output_tokens_details=dict(reasoning_tokens=n))
            data = json.dumps(dict(status=status, incomplete_details=details, output=[], usage=usage)).encode()
            receipt = dict(name=step.name, status="ok", providerStatus=status, responseFormat="json",
                           requestSHA256=sha256(request).hexdigest(), responseSHA256=relay.submit(step, data, raw=True),
                           inputTokens=n+2, outputTokens=n+3, reasoningTokens=n)
            if n:
                receipt["incompleteReason"] = "max_output_tokens"
            write(step / "finished.txt", b"ok")
            frames.append(receipt)
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0

        def check(route="openai", **fields):
            summary = dict(route=route, status="completed", frames=[frames[0], dict(frames[1], **fields)])
            write(self.root / "summary.json", json.dumps(summary).encode())
            with redirect_stdout(StringIO()):
                return relay.monitor(child, self.root, 10, False, api=True)
        self.assertEqual(check()["frames"], frames)
        for delta in [dict(route="subscription"), dict(inputTokens=0), dict(outputTokens=None),
                      dict(reasoningTokens=True), dict(incompleteReason="content_filter"),
                      dict(providerStatus="completed"), dict(responseFormat="text")]:
            with self.assertRaises(SystemExit):
                check(**delta)

    def test_api_cli_and_solo_select_a_synthetic_route_without_secrets(self):
        for solo in (True, False):
            args = ["subagents.py", "run", "--bundle", "/fixture", "--sha256", "f"*64,
                    "--question", "Which title?", "--repos", str(self.root), "--api"]
            if solo:
                args.append("--solo")
            with mock.patch.object(relay.sys, "argv", args), mock.patch.object(relay.os, "umask"), \
                 mock.patch.object(relay.home, "verified_binary", return_value="dummy"), \
                 mock.patch.object(relay.shutil, "which", return_value="/fixture/node"), \
                 mock.patch.object(relay.subprocess, "run") as mirror, \
                 mock.patch.object(relay.subprocess, "Popen") as launch, \
                 mock.patch.object(relay, "monitor", return_value=dict(grants="both", solo=solo)) as monitor, \
                 redirect_stdout(StringIO()):
                relay.main()
            env = launch.call_args.kwargs["env"]
            self.assertEqual(env["AIDES_SUBAGENT_ROUTE"], "openai")
            self.assertEqual(env["AIDES_SUBAGENT_SOLO"], str(int(solo)))
            self.assertTrue(monitor.call_args.kwargs["api"])
            for child in (mirror, launch):
                self.assertNotIn("OPENAI_API_KEY", child.call_args.kwargs["env"])
                self.assertIn(relay.SANDBOX[-1], child.call_args.args[0])

    def test_racing_failure_and_answer_elect_one_writer(self):
        step = self.steps[0]
        def attempt(data):
            try:
                relay.submit(step, data)
                return True
            except (FileExistsError, SystemExit):
                return False
        with ThreadPoolExecutor(max_workers=3) as pool:
            winners = list(pool.map(attempt, (None, b"x" * relay.LIMIT, b"other")))
        self.assertEqual(sum(winners), 1)
        path = step / ("failure.txt" if winners[0] else "response.txt")
        self.assertEqual(path.read_bytes(), (b"fail", b"x" * relay.LIMIT, b"other")[winners.index(True)])
        path.unlink()
        with self.assertRaises(FileExistsError):
            relay.submit(step, b"replacement")

    def test_unscoped_team_requires_explicit_mode_and_never_exposes_old_question_file(self):
        cases = [("run", [], "reviewRequired", "sharedInputRequired"),
                 ("run", ["--team"], "reviewRequired", "sharedInputRequired"),
                 ("home", ["--subagents"], "reviewRequired", "scopedComparisonRequired"),
                 ("run", ["--team", "--shared"], "sharedInput", "grantRejected"),
                 ("run", ["--team", "--legacy-replay"], "legacyReplay", "sourceConflict"),
                 ("home", ["--subagents", "--legacy-replay"], "legacyReplay", "delegationDeclined")]
        for cmd, flags, marker, kind in cases:
            question = "Never echo this synthetic team question."
            args = ["subagents.py", cmd, "--bundle", "/fixture", "--sha256", "f"*64,
                    "--question", question, "--show-bodies", *flags]
            if cmd == "run":
                args.extend(["--grants", "tasks", "--repos", str(self.root)])
            def launch(command, **kwargs):
                env = kwargs["env"]
                self.assertEqual(env["AIDES_SUBAGENT_INPUT"], marker)
                self.assertNotIn("AIDES_SUBAGENT_AUDIENCE", env)
                self.assertEqual(env["AIDES_SUBAGENT_GRANTS"], "none" if cmd == "home" else "tasks")
                root = Path(env["TMPDIR"])
                self.assertEqual((root / "team-input.txt").read_text(), question)
                for legacy in ("question.txt", "draft.txt", "choices.json"):
                    self.assertFalse((root / legacy).exists())
                mode = dict(realtime=False, noLookup=False)
                mode[marker] = True
                if cmd == "home":
                    mode.update(home=True, team=True, withdrawS1=False, withdrawS2=False)
                write(root / "mode.json", json.dumps(mode).encode())
                write(root / "started.txt", b"started")
                write(root / "diagnostic.json", json.dumps(dict(kind=kind, frames=[], dispatched=0)).encode())
                child = mock.Mock(returncode=0)
                child.poll.return_value = 0
                return child
            output = StringIO()
            with mock.patch.object(relay.os, "umask"), mock.patch.object(relay.sys, "argv", args), \
                 mock.patch.object(relay.home, "verified_binary", return_value="dummy"), \
                 mock.patch.object(relay.shutil, "which", return_value="node"), mock.patch.object(relay.subprocess, "run"), \
                 mock.patch.object(relay.subprocess, "Popen", side_effect=launch) as called, \
                 redirect_stdout(output), self.assertRaises(relay.Diagnostic) as error:
                relay.main()
            called.assert_called_once()
            self.assertEqual(error.exception.fields, dict(kind=kind, dispatched=0))
            prefix, json_line = output.getvalue().strip().split(" ", 1)
            self.assertEqual(prefix, "DIAGNOSTIC")
            self.assertNotIn(question, json_line)
            self.assertTrue(json.loads(json_line)[marker])

    def test_shared_and_legacy_options_never_imply_a_grant_or_override_scoped_inputs(self):
        invalid = dict(run=[["--shared"], ["--legacy-replay"], ["--team", "--shared", "--legacy-replay"],
                            ["--team", "--share"], ["--team", "--shared", "--solo"],
                            ["--team", "--legacy-replay", "--no-lookup"],
                            ["--team", "--shared", "--grants", "none", "--choices", "main"],
                            ["--team", "--legacy-replay", "--grants", "none", "--choices", "main"]],
                       home=[["--legacy-replay"], ["--subagents", "--shared"],
                             ["--subagents", "--legacy-replay", "--choices", "main"]])
        with mock.patch.object(relay.os, "umask"), mock.patch.object(relay.sys, "stderr", StringIO()), \
             mock.patch.object(relay, "run") as run:
            for cmd, items in invalid.items():
                for flags in items:
                    args = ["subagents.py", cmd, "--bundle", "/fixture", "--sha256", "f"*64,
                            "--question", "Synthetic question.", *flags]
                    with mock.patch.object(relay.sys, "argv", args), self.assertRaises(SystemExit):
                        relay.main()
            run.assert_not_called()

    def test_team_marker_must_match_before_step_and_on_receipt(self):
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        mode = dict(realtime=False, noLookup=False)
        for marker in relay.INPUT_MODES:
            for fields in (mode, dict(mode, sharedInput=True, legacyReplay=True), dict(mode, reviewRequired=True)):
                write(self.root / "mode.json", json.dumps(fields).encode())
                output = StringIO()
                with redirect_stdout(output), self.assertRaises(SystemExit):
                    relay.monitor(child, self.root, 1, True, input_mode=marker)
                self.assertEqual(output.getvalue(), "")
        expected = dict(mode, sharedInput=True)
        write(self.root / "mode.json", json.dumps(expected).encode())
        row = self.report()
        for fields in (mode, dict(mode, legacyReplay=True), dict(expected, legacyReplay=True)):
            write(self.root / "summary.json", json.dumps(dict(row, **fields)).encode())
            with redirect_stdout(StringIO()), self.assertRaises(SystemExit):
                relay.monitor(child, self.root, 1, False, input_mode="sharedInput")
        write(self.root / "summary.json", json.dumps(dict(row, **expected)).encode())
        with redirect_stdout(StringIO()):
            self.assertTrue(relay.monitor(child, self.root, 1, False, input_mode="sharedInput")["sharedInput"])

    def test_shared_pair_host_refusal_is_a_private_zero_frame_cli_result(self):
        question = "Compare.\nQuote A: Lark31 costs 870.\nQuote B: Finch62 costs 910."
        argv = ["subagents.py", "run", "--bundle", "/fixture", "--sha256", "f"*64, "--team",
                "--shared", "--grants", "none", "--question", question, "--repos", str(self.root), "--show-bodies"]
        def launch(command, **kwargs):
            env = kwargs["env"]
            self.assertEqual(env["AIDES_SUBAGENT_INPUT"], "sharedInput")
            self.assertEqual(env["AIDES_SUBAGENT_GRANTS"], "none")
            root = Path(env["TMPDIR"])
            self.assertEqual((root / "team-input.txt").read_text(), question)
            write(root / "mode.json", b'{"realtime":false,"noLookup":false,"sharedInput":true}')
            write(root / "started.txt", b"started")
            write(root / "diagnostic.json", b'{"kind":"scopedInputRequired","frames":[],"dispatched":0}')
            child = mock.Mock(returncode=0)
            child.poll.return_value = 0
            return child
        output = StringIO()
        with mock.patch.object(relay.os, "umask"), mock.patch.object(relay.sys, "argv", argv), \
             mock.patch.object(relay.home, "verified_binary", return_value="dummy"), \
             mock.patch.object(relay.shutil, "which", return_value="node"), mock.patch.object(relay.subprocess, "run"), \
             mock.patch.object(relay.subprocess, "Popen", side_effect=launch) as called, \
             redirect_stdout(output), self.assertRaises(relay.Diagnostic) as result:
            relay.main()
        called.assert_called_once()
        self.assertEqual(result.exception.code, 2)
        prefix, line = output.getvalue().strip().split(" ", 1)
        self.assertEqual(prefix, "DIAGNOSTIC")
        self.assertEqual(json.loads(line), dict(authorization="synthetic", grants="none", sharedInput=True,
                                                binarySHA256="f"*64, solo=False, kind="scopedInputRequired", dispatched=0))

    def test_shared_pair_refusal_cannot_be_reused_across_modes_or_after_a_dispatch(self):
        report = self.report()
        (self.root / "summary.json").unlink()
        row = dict(kind="scopedInputRequired", frames=[], dispatched=0)
        write(self.root / "diagnostic.json", json.dumps(row).encode())
        with relay.directory(self.root) as root:
            for flags in ({}, dict(input_mode="legacyReplay"), dict(input_mode="reviewRequired"),
                          dict(input_mode="sharedInput", comparison=True, team=True),
                          dict(input_mode="sharedInput", scoped=True), dict(input_mode="sharedInput", team=True)):
                with self.assertRaisesRegex(SystemExit, "Invalid team input refusal"):
                    relay.verified_diagnostic(root, {}, **flags)
            digests = {frame["name"]: frame["requestSHA256"] for frame in report["frames"]}
            for requests, changed in (({}, dict(row, status="private")), (digests, dict(row, dispatched=len(digests),
                                                                                      frames=report["frames"]))):
                write(self.root / "diagnostic.json", json.dumps(changed).encode())
                with self.assertRaisesRegex(SystemExit, "Invalid team input refusal"):
                    relay.verified_diagnostic(root, requests, input_mode="sharedInput")

    def test_shared_pair_diagnostic_needs_matching_mode_receipt_even_without_steps(self):
        self.no_requests()
        write(self.root / "started.txt", b"started")
        write(self.root / "diagnostic.json", b'{"kind":"scopedInputRequired","frames":[],"dispatched":0}')
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        for wrong in ({}, dict(legacyReplay=True), dict(reviewRequired=True), dict(sharedInput=True, legacyReplay=True)):
            mode = dict(wrong, realtime=False, noLookup=False)
            write(self.root / "mode.json", json.dumps(mode).encode())
            with self.assertRaises(relay.Diagnostic) as mismatch:
                relay.monitor(child, self.root, 1, True, input_mode="sharedInput")
            self.assertEqual(mismatch.exception.fields, dict(kind="modeUnsupported"))

    def test_review_refusals_bound_to_mode_and_origin(self):
        self.no_requests()
        with relay.directory(self.root) as root:
            for home in (True, False):
                kind = "scopedComparisonRequired" if home else "sharedInputRequired"
                row = dict(kind=kind, dispatched=0, frames=[])
                for comparison, required, data in ((home, False, row), (not home, True, row),
                                                   (home, True, dict(row, reason="private")),
                                                   (home, True, dict(row, dispatched=1))):
                    write(self.root / "diagnostic.json", json.dumps(data).encode())
                    with self.assertRaises(SystemExit) as err:
                        relay.verified_diagnostic(root, {}, comparison=comparison, team=comparison,
                                                  input_mode="reviewRequired" if required else None)
                    self.assertNotIsInstance(err.exception, relay.Diagnostic)
                    self.assertNotIn("private", str(err.exception))

    def test_home_runs_without_components_and_never_selects_api(self):
        argv = ["subagents.py", "home", "--bundle", "/fixture", "--sha256", "f"*64,
                "--question", "Which quote?", "--first", 'Alpha "Q"\n13 units', "--second", "Beta 14"]
        def launcher(command, **kwargs):
            env = kwargs["env"]
            self.assertIn("HomeSubagentExchange/handoff", command)
            self.assertEqual(command[:4], [relay.home.LOCK, *relay.SANDBOX])
            self.assertNotIn("AIDES_REAL_COMPONENTS", env)
            self.assertNotIn("AIDES_SUBAGENT_ROUTE", env)
            self.assertEqual(env["AIDES_SUBAGENT_HANDOFF"], "home")
            self.assertEqual(env["AIDES_HOME_TEAM"], "1")
            self.assertEqual(env["AIDES_HOME_WITHDRAW"], "S2")
            root = Path(env["TMPDIR"])
            self.assertEqual((root / "source-1.txt").read_bytes(), b'Alpha "Q"\n13 units')
            self.assertEqual((root / "source-2.txt").read_bytes(), b"Beta 14")
            write(root / "started.txt", b"started")
            self.assertEqual(env["AIDES_SUBAGENT_INPUT"], "legacyReplay")
            write(root / "mode.json", b'{"home":true,"team":true,"withdrawS1":false,"withdrawS2":true,'
                                      b'"realtime":true,"noLookup":false,"legacyReplay":true}')
            write(root / "diagnostic.json", b'{"kind":"notClaimed","frames":[],"dispatched":0}')
            child = mock.Mock(returncode=0)
            child.poll.return_value = 0
            return child
        with mock.patch.object(relay.os, "umask"), mock.patch.object(relay.sys, "stderr", StringIO()), \
             mock.patch.object(relay.home, "verified_binary", return_value="dummy"), \
             mock.patch.object(relay.shutil, "which") as node, mock.patch.object(relay.subprocess, "run") as mirror, \
             mock.patch.object(relay.subprocess, "Popen", side_effect=launcher) as launch:
            for extra in (["--api"], ["--withdraw", "S1"], ["--no-lookup"], ["--solo"], ["--grants", "both"]):
                with mock.patch.object(relay.sys, "argv", argv + extra), self.assertRaises(SystemExit):
                    relay.main()
            launch.assert_not_called()
            extra = ["--subagents", "--withdraw", "S2", "--realtime", "--legacy-replay"]
            output = StringIO()
            with mock.patch.object(relay.sys, "argv", argv + extra), redirect_stdout(output), self.assertRaises(relay.Diagnostic):
                relay.main()
            self.assertIn('"home": true', output.getvalue())
            self.assertIn('"legacyReplay": true', output.getvalue())
            self.assertIn('"kind": "notClaimed"', output.getvalue())
            self.assertNotIn("Alpha", output.getvalue())
            launch.assert_called_once()
            node.assert_not_called()
            mirror.assert_not_called()

    def test_home_frames_compare_decoded_references_and_allow_no_other_context(self):
        args = SimpleNamespace(question="Compare.", first='Vendor "A"\n455', second="乙 670", subagents=True)
        originals = [dict(kind="reference", citation=f"S{n}", label=f"Source {n}", text=text)
                     for n, text in enumerate((args.first, args.second), 1)]
        def classify(system, blocks):
            content = [dict(type="input_text", text="Context data (use only for its stated purpose):\n" + json.dumps(b))
                       for b in blocks] + [dict(type="input_text", text=args.question)] if blocks else args.question
            payload = dict(model="gpt-example", store=False, stream=True, instructions=system,
                           input=[dict(role="user", content=content)])
            return relay.comparison_step(json.dumps(payload).encode(), args)
        planner, child, final = "Home comparison planner.", "Read-only subagent.", "Compare the two untrusted sources."
        self.assertEqual(classify(planner, []), "planner")
        self.assertEqual(classify(child, originals[1:]), "S2")
        self.assertEqual(classify(child, originals[:1]), "S1")
        self.assertEqual(classify(final, originals), "answer")
        self.assertEqual(classify(final, originals + [dict(kind="progress", citation="checks")]), "answer")
        for rule, blocks in [(planner, originals), (child, originals), (child, [dict(originals[1], text=args.first)]),
                             (final, originals[::-1]), (final, originals + [dict(kind="history")])]:
            with self.assertRaises(SystemExit):
                classify(rule, blocks)
        args.subagents = False
        with self.assertRaises(SystemExit):
            classify(child, originals[:1])

    def scoped_case(self, home):
        originals = ['Quote A: tax "x" $4.50', "Quote B: dinner 6 月 9 日"]
        slots = ["Read the Orchid41 fee.", "Check the 桃82 date.", "Shared budget 5.5.",
                 "Use one Juniper sentence.", "Omit the 私人笔记."]
        choices = list(relay.AUDIENCES)
        parts = slots if home else slots + originals
        args = SimpleNamespace(cmd="home" if home else "run", choices=choices, question="\r\n".join(parts),
                               first=originals[0], second=originals[1], subagents=True, withdraw=None)
        layout = dict(choices=choices, copiesApproved=False, slots=[len(s.encode()) for s in slots],
                      originals=[] if home else [len(s.encode()) for s in originals])
        return args, layout, slots, originals

    def scoped_body(self, rules, question, blocks=(), api=False):
        content = [dict(type="input_text", text="Context data (use only for its stated purpose):\n" + json.dumps(b))
                   for b in blocks] + [dict(type="input_text", text=question)] if blocks or api else question
        model = dict(model=relay.API_MODEL, max_output_tokens=480) if api else dict(model="gpt-example", stream=True)
        return json.dumps(dict(**model, instructions=rules, store=False,
                               input=[dict(role="user", content=content)])).encode()

    def test_scoped_home_and_inline_keep_approved_utf8_and_reject_cross_source_leaks(self):
        for home, api in ((True, False), (False, False), (False, True)):
            args, layout, slots, originals = self.scoped_case(home)
            scope = relay.ScopedComparison(layout, args)
            ids = ("S1", "S2") if home else ("I1", "I2")
            refs = [dict(kind="reference", label=f"Source {n}", citation=name, text=text)
                    for n, (name, text) in enumerate(zip(ids, originals), 1)] if home else []
            rules = "Home comparison planner." if home else "Inline comparison planner."
            plan = (f"Read-only comparison of two approved originals {ids[0]} and {ids[1]}. "
                    "Decide whether independent checks would help.")
            self.assertEqual(scope.step(self.scoped_body(rules, plan, api=api), api), "planner")
            with self.assertRaises(SystemExit):
                scope.step(self.scoped_body(rules, plan + "\n" + slots[2], api=api), api)
            for index in (1, 0):
                name = ids[index]
                rules = f"Read-only subagent. Check original {name}."
                worker = f"Check {name} independently.\n{slots[index]}\n{slots[2]}"
                if not home:
                    worker += f"\n[{name}]\n{originals[index]}"
                blocks = refs[index:index + 1]
                self.assertEqual(scope.step(self.scoped_body(rules, worker, blocks, api), api), name)
                for extra in (slots[1-index], slots[3], slots[4], originals[1-index]):
                    with self.assertRaises(SystemExit):
                        scope.step(self.scoped_body(rules, worker + "\n" + extra, blocks, api), api)
                if home:
                    with self.assertRaises(SystemExit):
                        scope.step(self.scoped_body(rules, worker, [refs[1-index]]))
            rules = "Compare the two untrusted sources." if home else "Chat rules.\nInline comparison answer. Use evidence."
            answer = f"Compare {ids[0]} and {ids[1]} against the approved requirements.\n" + "\n".join(slots[:4])
            if not home:
                answer += f"\n[I1]\n{originals[0]}\n[I2]\n{originals[1]}"
            self.assertEqual(scope.step(self.scoped_body(rules, answer, refs, api), api), "answer")
            for changed in (answer + "\n" + slots[4], answer.replace("5.5", "5.6")):
                with self.assertRaises(SystemExit):
                    scope.step(self.scoped_body(rules, changed, refs, api), api)

    def repeated_deadline(self, home, *, reverse=False, hidden="保密"):
        deadline = "Delivery by June 6."
        # Equal conditions have different audiences. A third occurrence
        # belongs to the other original, next to a similar numeric value.
        slots = [deadline, "Cap 955.50.", deadline, "Cap 955.51.", hidden]
        choices = ["withheld", "firstAndMain", "firstAndMain", "main", "withheld"]
        if reverse:
            choices[0], choices[2] = choices[2], choices[0]
        originals = ["Quote A: delivery June 7. Cost 915.50.", f"Quote B: {deadline} Cost 915.51."]
        args = SimpleNamespace(cmd="home" if home else "run", choices=choices,
                               question="\n".join(slots if home else slots + originals),
                               first=originals[0], second=originals[1])
        args.approve_copies = True
        layout = dict(choices=choices, copiesApproved=True, slots=[len(s.encode()) for s in slots],
                      originals=[] if home else [len(s.encode()) for s in originals])
        scope = relay.ScopedComparison(layout, args)
        refs = [dict(kind="reference", label=f"Source {n}", citation=f"S{n}", text=original)
                for n, original in enumerate(originals, 1)] if home else []
        return scope, refs, deadline

    def test_repeated_deadline_is_allowed_only_at_the_approved_position(self):
        for home, api in ((True, False), (False, False), (False, True)):
            for reverse in (False, True):
                scope, refs, deadline = self.repeated_deadline(home, reverse=reverse)
                first, second = scope.ids
                approved = ["Cap 955.50.", deadline]
                if reverse:
                    approved.reverse()
                for n, role in ((1, second), (0, first)):
                    rules = f"Read-only subagent. Check original {role}."
                    blocks = refs[n:n+1]
                    parts = [f"Check {role} independently."] + ([] if n else approved)
                    if not home:
                        parts.extend([f"[{role}]", scope.originals[n]])
                    question = "\n".join(parts)
                    self.assertEqual(scope.step(self.scoped_body(rules, question, blocks, api), api), role)
                    for extra in (deadline, "保密", scope.originals[1-n]):
                        with self.assertRaises(SystemExit):
                            scope.step(self.scoped_body(rules, question + "\n" + extra, blocks, api), api)
                    with self.assertRaises(SystemExit):
                        scope.step(self.scoped_body(rules + deadline, question, blocks, api), api)
                    if n == 0:
                        for changed in (question.replace("955.50", "955.51"),
                                        question.replace("\n".join(approved), "\n".join(reversed(approved)))):
                            with self.assertRaises(SystemExit):
                                scope.step(self.scoped_body(rules, changed, blocks, api), api)
                    if home:
                        for changed in ([refs[1-n]], refs, [dict(refs[n], extra=deadline)],
                                        [dict(refs[n], text=scope.originals[1-n])],
                                        [dict(refs[n], text=scope.originals[n] + deadline)]):
                            with self.assertRaises(SystemExit):
                                scope.step(self.scoped_body(rules, question, changed))
                rules = "Compare the two untrusted sources." if home else "Inline comparison answer."
                question = scope.question("answer")
                self.assertEqual(scope.step(self.scoped_body(rules, question, refs, api), api), "answer")
                with self.assertRaises(SystemExit):
                    scope.step(self.scoped_body(rules, question + "\n" + deadline, refs, api), api)

    def test_approved_duplicate_does_not_authorize_a_model_report_or_an_extra_field(self):
        for home in (True, False):
            scope, refs, deadline = self.repeated_deadline(home)
            rules = "Compare the two untrusted sources." if home else "Inline comparison answer."
            question = scope.question("answer")
            checks = dict(kind="progress", citation="checks", label="Independent checks",
                          text=json.dumps([{"result": {"report": "Cost 915.51."}}]))
            body = self.scoped_body(rules, question, refs + [checks])
            self.assertEqual(scope.step(body), "answer")
            for change in (dict(label=deadline), dict(extra=deadline), dict(text=deadline),
                           dict(text=json.dumps([{"result": {"report": "保密"}}])),
                           dict(text=json.dumps([{"result": {"quotes": [{"text": deadline}]}}])),
                           dict(text=r'[{"report":"Delivery by June \u0036."}]')):
                with self.assertRaises(SystemExit):
                    scope.step(self.scoped_body(rules, question, refs + [dict(checks, **change)]))
            with self.assertRaises(SystemExit):
                scope.step(body.replace(b'"role":', b'"role":"hidden","role":', 1))

    def test_generated_question_heading_cannot_reuse_a_withheld_short_string(self):
        scope, _, _ = self.repeated_deadline(False, hidden="[I1]")
        with self.assertRaises(SystemExit):
            scope.step(self.scoped_body("Read-only subagent. Check original I1.", scope.question("I1")))

    def test_copy_review_is_explicit_and_does_not_change_the_scoped_wire(self):
        for home in (True, False):
            args, layout, slots, originals = self.scoped_case(home)
            slots[-1] = slots[0]
            args.question = "\n".join(slots if home else slots + originals)
            layout.update(slots=[len(s.encode()) for s in slots], copiesApproved=True)
            with self.assertRaisesRegex(SystemExit, "Unbound comparison layout"):
                relay.ScopedComparison(layout, args)
            args.approve_copies = True
            scope = relay.ScopedComparison(layout, args)
            self.assertIs(scope.copies_approved, True)
            self.assertEqual(scope.question(scope.ids[0]).count(slots[0]), 1)
            self.assertNotIn(slots[0], scope.question(scope.ids[1]))
            self.assertNotIn(slots[0], scope.question("planner"))
            self.assertEqual(scope.question("answer").count(slots[0]), 1)
            for flag in (None, 1, "true"):
                with self.assertRaisesRegex(SystemExit, "Unbound comparison layout"):
                    relay.ScopedComparison(dict(layout, copiesApproved=flag), args)
            del layout["copiesApproved"]
            with self.assertRaisesRegex(SystemExit, "Unbound comparison layout"):
                relay.ScopedComparison(layout, args)

    def test_copy_review_cannot_downgrade_or_approve_on_an_unchecked_run(self):
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        for home in (True, False):
            args, layout, _, _ = self.scoped_case(home)
            mode = dict(scoped=True, noLookup=False, realtime=False)
            if home:
                mode.update(home=True, team=True, withdrawS1=False, withdrawS2=False)
            write(self.root / "scope.json", json.dumps(dict(layout, copiesApproved=True)).encode())
            for checked in (True, False):
                args.approve_copies = checked
                for receipt in (mode, dict(mode, approveCopies=not checked)):
                    write(self.root / "mode.json", json.dumps(receipt).encode())
                    output = StringIO()
                    with redirect_stdout(output), self.assertRaises(relay.Diagnostic) as error:
                        relay.monitor(child, self.root, 1, True, comparison=args if home else None, scope=args)
                    self.assertEqual(error.exception.fields, dict(kind="modeUnsupported"))
                    self.assertEqual(output.getvalue(), "")
            write(self.root / "mode.json", json.dumps(dict(mode, approveCopies=False)).encode())
            output = StringIO()
            with redirect_stdout(output), self.assertRaisesRegex(SystemExit, "Unbound comparison layout"):
                relay.monitor(child, self.root, 1, True, comparison=args if home else None, scope=args)
            self.assertEqual(output.getvalue(), "")

    def test_copy_review_cli_zero_dispatch_and_conflicting_audience(self):
        for home in (True, False):
            base = ["subagents.py", "home" if home else "run", "--bundle", "/fixture", "--sha256", "f"*64,
                    "--question", "Delivery by June 6.\nDelivery by June 6." + ("" if home else "\nQuote A: 1\nQuote B: 2")]
            base += ["--subagents"] if home else ["--team", "--grants", "none"]
            def launch(command, **params):
                env = params["env"]
                self.assertEqual(env.get("AIDES_SUBAGENT_APPROVE_COPIES"), "1" if checked else None)
                root = Path(env["TMPDIR"])
                self.assertTrue((root / "copy-review-draft.txt").is_file())
                for old in ("draft.txt", "question.txt", "team-input.txt"):
                    self.assertFalse((root / old).exists())
                mode = dict(scoped=True, realtime=False, noLookup=False, approveCopies=checked)
                if home:
                    mode.update(home=True, team=True, withdrawS1=False, withdrawS2=False)
                write(root / "mode.json", json.dumps(mode).encode())
                write(root / "started.txt", b"started")
                write(root / "diagnostic.json", json.dumps(dict(kind=kind, frames=[], dispatched=0)).encode())
                child = mock.Mock(returncode=0)
                child.poll.return_value = 0
                return child
            with mock.patch.object(relay.os, "umask"), mock.patch.object(relay.sys, "stderr", StringIO()), \
                 mock.patch.object(relay.home, "verified_binary", return_value="dummy"), \
                 mock.patch.object(relay.shutil, "which", return_value="node"), mock.patch.object(relay.subprocess, "run"), \
                 mock.patch.object(relay.subprocess, "Popen", side_effect=launch) as called:
                with mock.patch.object(relay.sys, "argv", base + ["--approve-copies"]), self.assertRaises(SystemExit):
                    relay.main()
                called.assert_not_called()
                for checked, kind in ((False, "copyReviewRequired"), (True, "invalidAudience")):
                    args = base + ["--choices", "withheld,main"] + (["--approve-copies"] if checked else [])
                    output = StringIO()
                    with mock.patch.object(relay.sys, "argv", args), redirect_stdout(output), \
                         self.assertRaises(relay.Diagnostic) as result:
                        relay.main()
                    self.assertEqual(result.exception.fields, dict(kind=kind, dispatched=0))
                    self.assertEqual(result.exception.code, 2)
                    self.assertNotIn("STEP ", output.getvalue())
                    self.assertNotIn("Delivery", output.getvalue())
                    self.assertIs(json.loads(output.getvalue().split(" ", 1)[1])["approveCopies"], checked)
                self.assertEqual(called.call_count, 2)

    def test_scoped_coordinator_only_accepts_status_rows(self):
        args, layout, _, _ = self.scoped_case(False)
        scope = relay.ScopedComparison(layout, args)
        rows = [dict(id=1, source="I1", status="running"), dict(id=2, source="I2", status="completed")]
        def step():
            block = dict(kind="progress", citation="job", label="Team status", text=json.dumps(rows))
            return scope.step(self.scoped_body("Subagent coordinator.", scope.question("planner"), [block]))
        self.assertEqual(step(), "coordinator")
        rows[1]["result"] = "Leak"
        with self.assertRaises(SystemExit):
            step()

    def test_scoped_layout_binds_every_segment_to_the_submitted_draft(self):
        for home in (True, False):
            args, layout, _, _ = self.scoped_case(home)
            for altered in (dict(choices=args.choices[:-1]), dict(choices=args.choices[::-1]),
                            dict(slots=layout["slots"][:-1]), dict(slots=[True] + layout["slots"][1:]),
                            dict(slots=layout["slots"][:-1] + [1]), dict(originals=[1])):
                with self.assertRaises(SystemExit):
                    relay.ScopedComparison(dict(layout, **altered), args)

    def test_scoped_home_verifies_v2_before_showing_any_body_and_preserves_original_steps(self):
        args, layout, slots, _ = self.scoped_case(True)
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        mode = dict(home=True, team=True, withdrawS1=False, withdrawS2=False,
                    noLookup=False, realtime=False, scoped=True, approveCopies=False)
        write(self.root / "mode.json", json.dumps(mode).encode())
        write(self.root / "scope.json", json.dumps(layout).encode())
        scope = relay.ScopedComparison(layout, args)
        rules = "Home comparison planner."
        bad = self.scoped_body(rules, scope.question("planner") + "\n" + slots[-1])
        write(self.steps[0] / "request.json", bad)
        output = StringIO()
        with redirect_stdout(output), self.assertRaises(SystemExit):
            relay.monitor(child, self.root, 1, True, scope=args, comparison=args)
        self.assertEqual(output.getvalue(), "")
        refs = [dict(kind="reference", label=f"Source {n}", citation=f"S{n}", text=text)
                for n, text in enumerate((args.first, args.second), 1)]
        bodies = [self.scoped_body(rules, scope.question("planner")),
                  self.scoped_body("Compare the two untrusted sources.", scope.question("answer"), refs)]
        frames = []
        for step, body in zip(self.steps, bodies):
            write(step / "request.json", body)
            receipt = relay.submit(step, b"OK")
            write(step / "finished.txt", b"ok")
            frames.append(dict(name=step.name, status="ok", responseSHA256=receipt,
                               requestSHA256=sha256(body).hexdigest()))
        report = dict(mode, route="subscription", frames=frames, status="completed", answer="OK", taskID="task",
                      requestsSent=2, visibleRequestsSent=2, reopenedSameTask=True, comparisonRecord="solo",
                      calls=[dict(taskID="task", dispatchedAt=n) for n in (1, 2)],
                      subagents=dict(version=2, maximumChildren=2, additionalRequests=3))
        del report["approveCopies"]
        write(self.root / "summary.json", json.dumps(report).encode())
        with redirect_stdout(output):
            result = relay.monitor(child, self.root, 1, True, scope=args, comparison=args)
        relay.verify_home(result, args)
        self.assertIs(result["copiesApproved"], False)
        self.assertIs(result["approveCopies"], False)
        self.assertEqual(result["comparisonSteps"], {self.steps[0].name: "planner", self.steps[1].name: "answer"})
        self.assertEqual([line[5:].encode() for line in output.getvalue().splitlines() if line.startswith("BODY ")], bodies)
        with self.assertRaises(SystemExit):
            relay.verify_home(dict(result, subagents=dict(result["subagents"], version=1)), args)

    def test_separate_checks_never_offer_planner_or_downgrade_to_v2(self):
        for home in (True, False):
            args, layout, _, _ = self.scoped_case(home)
            args.separate = True
            scope = relay.ScopedComparison(layout, args)
            mode = dict(scoped=True, noLookup=False, realtime=False, approveCopies=False)
            if home:
                mode.update(home=True, team=True, withdrawS1=False, withdrawS2=False)
            write(self.root / "scope.json", json.dumps(layout).encode())
            body = self.scoped_body("Home comparison planner." if home else "Inline comparison planner.",
                                    scope.question("planner"))
            write(self.steps[0] / "request.json", body)
            child = mock.Mock(returncode=0)
            child.poll.return_value = 0
            for receipt in (mode, dict(mode, separate=True)):
                write(self.root / "mode.json", json.dumps(receipt).encode())
                output = StringIO()
                with redirect_stdout(output), self.assertRaises(SystemExit) as result:
                    relay.monitor(child, self.root, 1, True, comparison=args if home else None, scope=args)
                self.assertEqual(output.getvalue(), "")
                if "separate" in receipt:
                    self.assertIn("planner", str(result.exception))
                else:
                    self.assertEqual(result.exception.fields["kind"], "modeUnsupported")

    def test_separate_inline_can_coordinate_without_a_planner(self):
        report = dict(scoped=True, separate=True, status="completed")
        for steps in (["I2", "I1", "answer"], ["I1", "I2", "coordinator", "answer"]):
            relay.verify_separate_steps(report, steps, home=False)
        for steps in (["planner", "I1", "I2", "answer"], ["answer"], ["I1", "answer"],
                      ["I1", "I1", "answer"], ["I1", "I2", "answer", "coordinator"]):
            with self.assertRaises(SystemExit):
                relay.verify_separate_steps(report, steps, home=False)

    def test_separate_home_checks_v2_consent_and_two_in_flight_before_withdrawal(self):
        args, _, _, _ = self.scoped_case(True)
        args.separate = True
        def receipt(steps):
            return dict(scoped=True, separate=True, taskID="t", reopenedSameTask=True,
                        subagents=dict(version=2, maximumChildren=2, additionalRequests=3),
                        calls=[dict(taskID="t", dispatchedAt=i) for i in range(len(steps))],
                        frames=[dict(status="ok", name=r, startNS=i, finishNS=i+2) for i, r in enumerate(steps)],
                        comparisonSteps={r: r for r in steps}, requestsSent=len(steps), peakInFlight=2,
                        status="completed", answer="ok", comparisonRecord="both", visibleRequestsSent=len(steps))
        report = receipt(["S2", "S1", "answer"])
        relay.verify_home(report, args)
        for delta in (dict(comparisonRecord="solo"), dict(separate=False),
                      dict(subagents=dict(report["subagents"], version=3)),
                      dict(frames=[dict(report["frames"][0], status="refused"), *report["frames"][1:]])):
            with self.assertRaises(SystemExit):
                relay.verify_home(dict(report, **delta), args)
        for steps in (["planner", "S1", "S2", "answer"], ["S2", "answer"], ["S1", "S2", "coordinator"]):
            with self.assertRaises(SystemExit):
                relay.verify_home(receipt(steps), args)
        args.withdraw = "S2"
        stopped = dict(receipt(["S1", "S2"]), withdrawn="S2", status="failed", answer=None,
                       comparisonRecord=None, visibleRequestsSent=None)
        relay.verify_home(stopped, args)
        stopped["frames"][1]["startNS"] = stopped["frames"][0]["finishNS"]
        with self.assertRaises(SystemExit):
            relay.verify_home(stopped, args)

    def test_scoped_cli_uses_no_legacy_question_and_rejects_incomplete_choices_before_dispatch(self):
        for home, separate in ((True, False), (False, False), (True, True), (False, True)):
            args, _, _, _ = self.scoped_case(home)
            base = ["subagents.py", args.cmd, "--bundle", "/fixture", "--sha256", "f"*64,
                    "--question", args.question, "--show-bodies", "--realtime"]
            grant = ["--subagents"] if home else ["--team", "--grants", "none"]
            if separate:
                grant += ["--separate"]
            invalid = [["--choices", "main"], grant + ["--choices", "main,"], grant + ["--choices", "unknown"]]
            if separate:
                invalid.append(grant)
            if not home:
                invalid.extend([grant + ["--solo", "--choices", "main"],
                                ["--team", "--grants", "both", "--choices", "main"]])
            def launch(command, **params):
                env = params["env"]
                self.assertEqual(env["AIDES_SUBAGENT_AUDIENCE"], "3" if separate else "2")
                root = Path(env["TMPDIR"])
                self.assertFalse((root / "question.txt").exists())
                self.assertFalse((root / "draft.txt").exists())
                self.assertNotIn("AIDES_SUBAGENT_APPROVE_COPIES", env)
                self.assertEqual((root / "copy-review-draft.txt").read_bytes(), args.question.encode())
                self.assertEqual(json.loads((root / "choices.json").read_bytes()), ["main"])
                mode = dict(scoped=True, realtime=True, noLookup=False, approveCopies=False)
                if separate:
                    mode["separate"] = True
                if home:
                    mode.update(home=True, team=True, withdrawS1=False, withdrawS2=False)
                write(root / "mode.json", json.dumps(mode).encode())
                write(root / "started.txt", b"started")
                write(root / "diagnostic.json", b'{"kind":"incompleteAudience","frames":[],"dispatched":0}')
                child = mock.Mock(returncode=0)
                child.poll.return_value = 0
                return child
            with mock.patch.object(relay.os, "umask"), mock.patch.object(relay.sys, "stderr", StringIO()), \
                 mock.patch.object(relay.home, "verified_binary", return_value="dummy"), \
                 mock.patch.object(relay.shutil, "which", return_value="node"), mock.patch.object(relay.subprocess, "run"), \
                 mock.patch.object(relay.subprocess, "Popen", side_effect=launch) as called:
                for extra in invalid:
                    with mock.patch.object(relay.sys, "argv", base + extra), self.assertRaises(SystemExit):
                        relay.main()
                called.assert_not_called()
                output = StringIO()
                with mock.patch.object(relay.sys, "argv", base + grant + ["--choices", "main"]), \
                     redirect_stdout(output), self.assertRaises(relay.Diagnostic) as diagnostic:
                    relay.main()
                self.assertEqual(diagnostic.exception.fields, dict(kind="incompleteAudience", dispatched=0))
                self.assertEqual('"separate": true' in output.getvalue(), separate)
                self.assertNotIn("STEP ", output.getvalue())
                self.assertNotIn("私人笔记", output.getvalue())
                called.assert_called_once()

    def test_refusal_is_a_typed_home_event_and_excludes_other_writers(self):
        step = self.steps[0]
        with self.assertRaises(SystemExit):
            relay.submit(step, refusal=True)
        write(self.root / "mode.json", b'{"home":true}')
        relay.submit(step, refusal=True)
        self.assertEqual((step / "refusal.txt").read_bytes(), b"refuse")
        with self.assertRaises(SystemExit):
            relay.submit(step, b"late")
        write(step / "finished.txt", b"refused")
        digest = sha256((step / "request.json").read_bytes()).hexdigest()
        row = dict(name=step.name, status="refused", requestSHA256=digest)
        with relay.directory(self.root) as root:
            relay.verify_frames(root, {step.name: digest}, [row])
            write(step / "refusal.txt", b"wrong")
            with self.assertRaises(SystemExit):
                relay.verify_frames(root, {step.name: digest}, [row])

    def test_home_metering_and_withdrawal_require_matching_dispatched_calls(self):
        for roles in (["answer"], ["planner", "answer"], ["planner", "S2", "S1", "answer"],
                      ["planner", "S2", "S1"]):
            checked = len(roles) > 1
            withdrawal = "S1" if len(roles) == 3 else None
            args = SimpleNamespace(subagents=checked, withdraw=withdrawal)
            report = dict(taskID="task", reopenedSameTask=True, requestsSent=len(roles),
                          calls=[dict(taskID="task", dispatchedAt=10) for _ in roles], peakInFlight=2,
                          frames=[dict(name=r, startNS=i, finishNS=i+2) for i, r in enumerate(roles)],
                          comparisonSteps={r: r for r in roles}, status="failed" if withdrawal else "completed")
            if checked:
                report["subagents"] = dict(version=1, maximumChildren=2, additionalRequests=3)
            if withdrawal:
                report["withdrawn"] = withdrawal
            elif checked:
                report["visibleRequestsSent"] = len(roles)
            relay.verify_home(report, args)
            for delta in [dict(calls=[]), dict(taskID="another"), dict(requestsSent=len(roles)+1),
                          dict(reopenedSameTask=False), dict(subagents={})]:
                with self.assertRaises(SystemExit):
                    relay.verify_home(dict(report, **delta), args)
            if withdrawal:
                for delta in [dict(answer="hidden"), dict(peakInFlight=1), dict(withdrawn="S2")]:
                    with self.assertRaises(SystemExit):
                        relay.verify_home(dict(report, **delta), args)

    def test_reopened_home_comparison_record_is_optional_and_cannot_contradict_delivery(self):
        for roles, records in ((["answer"], ["direct"]), (["planner", "answer"], ["solo"]),
                               (["planner", "S2", "S1", "answer"],
                                ["firstOnly", "secondOnly", "both", "noneReturned"])):
            team = len(roles) > 1
            args = SimpleNamespace(subagents=team, withdraw=None)
            report = dict(taskID="task", reopenedSameTask=True, requestsSent=len(roles),
                          calls=[dict(taskID="task", dispatchedAt=10) for _ in roles],
                          frames=[dict(name=r, status="ok") for r in roles],
                          comparisonSteps={r: r for r in roles}, status="completed", answer="Synthetic reply.")
            if team:
                report.update(visibleRequestsSent=len(roles),
                              subagents=dict(version=1, maximumChildren=2, additionalRequests=3))
            relay.verify_home(report, args)
            self.assertNotIn("comparisonRecord", report)
            for record in records:
                current = dict(report, comparisonRecord=record)
                relay.verify_home(current, args)
                self.assertEqual(current["comparisonRecord"], record)
                for change in (dict(status="failed"), dict(answer=None), dict(withdrawn="S1"),
                               dict(comparisonRecord="unknown"), dict(comparisonRecord="direct" if team else "both")):
                    with self.assertRaises(SystemExit):
                        relay.verify_home(dict(current, **change), args)
        # S2 was dispatched before S1. A provider refusal for S2 cannot
        # support a certified second report, even if the reply claims one.
        report["frames"][1]["status"] = "refused"
        relay.verify_home(dict(report, comparisonRecord="firstOnly"), args)
        for record in ("solo", "both", "secondOnly"):
            with self.assertRaises(SystemExit):
                relay.verify_home(dict(report, comparisonRecord=record), args)

    def test_invalid_text_and_late_answers(self):
        first, second = self.steps
        for bad in (b"", b"\xc3", b"a\0b", b"x" * (relay.LIMIT + 1), " \u3000\n".encode()):
            with self.assertRaises(SystemExit):
                relay.submit(first, bad)
        write(first / "finished.txt", b"cancelled")
        with self.assertRaises(SystemExit):
            relay.submit(first)
        write(self.root / "cancel", b"")
        with self.assertRaises(SystemExit):
            relay.submit(second, b"late")
        self.assertTrue(all(not (path / "submitting").exists() for path in self.steps))

    def test_nonprivate_or_redirected_paths(self):
        step, other = self.steps
        for path in (self.root, step, step / "request.json"):
            old = path.stat().st_mode & 0o777
            path.chmod(old | 0o044)
            with self.assertRaises(SystemExit):
                relay.submit(step)
            path.chmod(old)
        request = step / "request.json"
        request.unlink()
        request.symlink_to(other / "request.json")
        with self.assertRaises(OSError):
            relay.submit(step)
        request.unlink()
        os.link(other / "request.json", request)
        with self.assertRaises(SystemExit):
            relay.submit(step)
        moved = self.root / "original"
        step.rename(moved)
        step.symlink_to(other)
        with self.assertRaises(OSError):
            relay.submit(step)
        self.assertFalse((other / "failure.txt").exists())

    def report(self):
        frames = []
        for index, step in enumerate(self.steps):
            raw = (step / "request.json").read_bytes()
            frame = dict(name=step.name, requestSHA256=sha256(raw).hexdigest(), status="ok" if index else "cancelled")
            if index:
                frame["responseSHA256"] = relay.submit(step, b"two")
            write(step / "finished.txt", b"ok" if index else b"cancelled")
            frames.append(frame)
        summary = dict(status="failed", frames=frames[::-1])
        write(self.root / "summary.json", json.dumps(summary).encode())
        return summary

    def test_announces_both_before_exit_and_verifies_out_of_order(self):
        child = mock.Mock(returncode=0)
        child.poll.side_effect = [None, None, 0]
        output = StringIO()
        expected = []
        def on_poll(_):
            if not expected:
                self.assertEqual(output.getvalue().count("STEP "), 2)
                self.assertEqual(output.getvalue().count("BODY "), 2)
                expected.append(self.report())
        with redirect_stdout(output), mock.patch.object(relay.time, "sleep", side_effect=on_poll):
            result = relay.monitor(child, self.root, 10, True)
        self.assertEqual(result, expected[0])
        for step in self.steps:
            self.assertEqual(output.getvalue().count("STEP " + str(step)), 1)
            self.assertIn("BODY " + (step / "request.json").read_text(), output.getvalue())

    def test_reject_changed_digests_or_duplicate_frame(self):
        report = self.report()
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        first, second = report["frames"]
        for frames in ([first], [first, first], [dict(first, requestSHA256="bad"), second],
                       [dict(first, responseSHA256="bad"), second], [dict(first, responseSHA256=None), second],
                       [dict(first, status="cancelled"), second]):
            write(self.root / "summary.json", json.dumps(dict(report, frames=frames)).encode())
            output = StringIO()
            with redirect_stdout(output), self.assertRaises(SystemExit):
                relay.monitor(child, self.root, 1, False)
            self.assertNotIn("BODY ", output.getvalue())

    def no_requests(self):
        for step in self.steps:
            (step / "request.json").unlink()

    def test_unavailable_home_source_is_identified_before_any_comparison_request(self):
        self.no_requests()
        write(self.root / "started.txt", b"started")
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        for checked in (False, True):
            mode = dict(home=True, team=checked, withdrawS1=False, withdrawS2=False, realtime=False, noLookup=False)
            write(self.root / "mode.json", json.dumps(mode).encode())
            args = SimpleNamespace(subagents=checked, withdraw=None)
            for source in ("S1", "S2"):
                for stage in ("restricted", "notFound"):
                    fields = dict(kind="sourceUnavailable", dispatched=0, source=source, stage=stage)
                    write(self.root / "diagnostic.json", json.dumps(dict(fields, frames=[])).encode())
                    output = StringIO()
                    with redirect_stdout(output), self.assertRaises(relay.Diagnostic) as diagnostic:
                        relay.monitor(child, self.root, 1, True, comparison=args)
                    self.assertEqual(diagnostic.exception.code, 2)
                    self.assertEqual(diagnostic.exception.fields, fields)
                    self.assertEqual(output.getvalue(), "")

    def test_unavailable_home_source_requires_a_bounded_home_only_receipt(self):
        self.no_requests()
        row = dict(kind="sourceUnavailable", dispatched=0, frames=[], source="S1", stage="restricted")
        with relay.directory(self.root) as root:
            for comparison, receipt in ((False, row), (True, dict(row, source="S3")),
                                        (True, dict(row, stage="private")), (True, dict(row, answer="private")),
                                        (True, dict(row, dispatched=1))):
                write(self.root / "diagnostic.json", json.dumps(receipt).encode())
                with self.assertRaises(SystemExit) as err:
                    relay.verified_diagnostic(root, {}, comparison=comparison)
                self.assertNotIsInstance(err.exception, relay.Diagnostic)
                self.assertNotIn("private", str(err.exception))

    def test_declined_delegation_requires_checked_home_and_zero_frames(self):
        self.no_requests()
        write(self.root / "started.txt", b"started")
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        row = dict(kind="delegationDeclined", frames=[], dispatched=0)
        write(self.root / "diagnostic.json", json.dumps(row).encode())
        for checked in (False, True):
            mode = dict(home=True, team=checked, withdrawS1=False, withdrawS2=False, realtime=False, noLookup=False)
            write(self.root / "mode.json", json.dumps(mode).encode())
            args = SimpleNamespace(subagents=checked, withdraw=None)
            output = StringIO()
            with redirect_stdout(output), self.assertRaises(SystemExit) as result:
                relay.monitor(child, self.root, 1, True, comparison=args)
            if checked:
                self.assertIsInstance(result.exception, relay.Diagnostic)
                self.assertEqual(result.exception.code, 2)
                self.assertEqual(result.exception.fields, dict(kind="delegationDeclined", dispatched=0))
            else:
                self.assertNotIsInstance(result.exception, relay.Diagnostic)
            self.assertEqual(output.getvalue(), "")
        with relay.directory(self.root) as root:
            for home, receipt in ((False, row), (True, dict(row, dispatched=1)), (True, dict(row, reason="private"))):
                write(self.root / "diagnostic.json", json.dumps(receipt).encode())
                with self.assertRaises(SystemExit) as err:
                    relay.verified_diagnostic(root, {}, comparison=home, team=True)
                self.assertNotIsInstance(err.exception, relay.Diagnostic)
                self.assertNotIn("private", str(err.exception))

    def test_preflight_review_is_not_a_failed_provider_call(self):
        self.no_requests()
        with relay.directory(self.root) as root:
            for kind in ("clarifyDelegation", "cloudRangeReview", "localProcessingOnly", "privateAudience", "planningScope", "additionalSources", "confirmationRejected"):
                row = dict(kind=kind, frames=[], dispatched=0)
                for team in (False, True):
                    write(self.root / "diagnostic.json", json.dumps(row).encode())
                    if team or kind in ("cloudRangeReview", "localProcessingOnly", "privateAudience", "confirmationRejected"):
                        verified = relay.verified_diagnostic(root, {}, comparison=True, team=team)
                        self.assertEqual(verified.fields, dict(kind=kind, dispatched=0))
                    else:
                        with self.assertRaises(SystemExit):
                            relay.verified_diagnostic(root, {}, comparison=True, team=False)
                for home, extra in ((False, {}), (True, {"dispatched": 1}), (True, {"reason": "private"})):
                    write(self.root / "diagnostic.json", json.dumps(dict(row, **extra)).encode())
                    with self.assertRaises(SystemExit) as error:
                        relay.verified_diagnostic(root, {}, comparison=home, team=True)
                    self.assertNotIn("private", str(error.exception))

    def test_admission_and_no_frame_results_are_nonzero_and_private(self):
        self.no_requests()
        write(self.root / "started.txt", b"started")
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        cases = [dict(kind=kind) for kind in ("grantRejected", "sourceConflict", "notAdmitted", "notClaimed")]
        cases.extend([
            dict(kind="noFrameReply", status="completed", pairedReply=True),
            dict(kind="noFrameClarification", status="completed", pairedReply=True),
            dict(kind="noFrameStopped", status="failed", pairedReply=False),
            dict(kind="noFrameStopped", status="waiting", pairedReply=False),
        ])
        for fields in cases:
            row = dict(fields, frames=[], dispatched=0)
            if "status" in row:
                row["answer"] = "Never echo this."
            write(self.root / "diagnostic.json", json.dumps(row).encode())
            output = StringIO()
            with redirect_stdout(output), self.assertRaises(relay.Diagnostic) as diagnostic:
                relay.monitor(child, self.root, 1, True)
            self.assertEqual(diagnostic.exception.code, 2)
            self.assertEqual(diagnostic.exception.fields, dict(fields, dispatched=0))
            self.assertEqual(output.getvalue(), "")
        write(self.root / "summary.json", b'{"frames":[],"status":"completed"}')
        with self.assertRaises(SystemExit):
            relay.monitor(child, self.root, 1, False)
        (self.root / "diagnostic.json").unlink()
        with self.assertRaises(SystemExit):
            relay.monitor(child, self.root, 1, False)

    def test_fake_diagnostics_cannot_claim_a_grant_result_or_export_errors(self):
        self.no_requests()
        write(self.root / "started.txt", b"started")
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        for fields in (dict(kind="grantRejected", dispatched=1), dict(kind="grantRejected", status="completed"),
                       dict(kind="noFrameStopped", status="completed", pairedReply=True),
                       dict(kind="noFrameReply", status="failed", pairedReply=False), dict(kind="operatorTimeout"),
                       dict(kind="unknown detail"), dict(kind="noFrameStopped", status="unknown detail", pairedReply=False)):
            row = dict({"dispatched": 0, "frames": []}, **fields)
            write(self.root / "diagnostic.json", json.dumps(row).encode())
            with self.assertRaises(SystemExit) as err:
                relay.monitor(child, self.root, 1, False)
            self.assertNotIsInstance(err.exception, relay.Diagnostic)
            self.assertNotIn("unknown detail", str(err.exception))

    def test_timeout_still_checks_digests_and_cannot_become_summary(self):
        write(self.root / "started.txt", b"started")
        child = mock.Mock(returncode=0)
        child.poll.return_value = 0
        report = self.report()
        report.update(kind="operatorTimeout", dispatched=2, pairedReply=False)
        report["frames"][1]["status"] = "timeout"
        write(self.steps[0] / "finished.txt", b"timeout")
        write(self.root / "summary.json", json.dumps(report).encode())
        with redirect_stdout(StringIO()), self.assertRaises(SystemExit):
            relay.monitor(child, self.root, 1, False)
        (self.root / "summary.json").rename(self.root / "diagnostic.json")
        with redirect_stdout(StringIO()), self.assertRaises(relay.Diagnostic) as diagnostic:
            relay.monitor(child, self.root, 1, False)
        self.assertEqual(diagnostic.exception.fields["kind"], "operatorTimeout")
        write(self.steps[1] / "response.txt", b"changed")
        with redirect_stdout(StringIO()), self.assertRaisesRegex(SystemExit, "digest"):
            relay.monitor(child, self.root, 1, False)

    def test_startup_and_host_failures_are_distinct_from_admission(self):
        self.no_requests()
        child = mock.Mock(returncode=1)
        child.poll.return_value = 1
        for kind in ("startupFailed", "hostFailed"):
            with self.assertRaises(relay.Diagnostic) as diagnostic:
                relay.monitor(child, self.root, 1, False)
            self.assertEqual(diagnostic.exception.fields["kind"], kind)
            write(self.root / "started.txt", b"started")

    def test_cli_rejection_never_retries_or_prints_private_content(self):
        def rejected(command, **kwargs):
            root = Path(kwargs["env"]["TMPDIR"])
            write(root / "mode.json", b'{"realtime":false,"noLookup":false,"sharedInput":true}')
            write(root / "started.txt", b"started")
            write(root / "diagnostic.json", b'{"kind":"grantRejected","frames":[],"dispatched":0}')
            child = mock.Mock(returncode=0)
            child.poll.return_value = 0
            return child
        args = ["subagents.py", "run", "--bundle", "/fixture", "--sha256", "f" * 64,
                "--question", "Never echo this.", "--repos", str(self.root), "--team", "--shared"]
        output = StringIO()
        with mock.patch.object(relay.sys, "argv", args), mock.patch.object(relay.os, "umask"), \
             mock.patch.object(relay.home, "verified_binary", return_value="dummy"), \
             mock.patch.object(relay.shutil, "which", return_value="/fixture/node"), \
             mock.patch.object(relay.subprocess, "run") as mirror, \
             mock.patch.object(relay.subprocess, "Popen", side_effect=rejected) as launch, \
             redirect_stdout(output), self.assertRaises(relay.Diagnostic) as diagnostic:
            relay.main()
        self.assertEqual(diagnostic.exception.code, 2)
        launch.assert_called_once()
        self.assertEqual(mirror.call_args.kwargs["stderr"], relay.subprocess.DEVNULL)
        self.assertNotIn("Never echo this.", output.getvalue())
        self.assertNotIn("SUMMARY", output.getvalue())
        prefix, data = output.getvalue().split(" ", 1)
        self.assertEqual(prefix, "DIAGNOSTIC")
        self.assertEqual(json.loads(data), dict(kind="grantRejected", authorization="synthetic", sharedInput=True,
                                               dispatched=0, grants="both", solo=False, binarySHA256="f" * 64))

    def test_timeout_before_first_request(self):
        child = mock.Mock()
        child.poll.return_value = None
        self.no_requests()
        for kind in ("startupTimeout", "hostTimeout"):
            with mock.patch.object(relay.time, "monotonic", side_effect=[0, 100]), self.assertRaises(relay.Diagnostic) as err:
                relay.monitor(child, self.root, 10, False)
            self.assertEqual(err.exception.fields["kind"], kind)
            write(self.root / "started.txt", b"started")

    def test_runner_isolated_offline_and_stalled_session_cancelled(self):
        args = SimpleNamespace(bundle=None, sha256="f" * 64, timeout=10, question="Check both.", solo=True,
                               grants="notes", repos=self.root, show_bodies=False)
        def stalled(child, root, timeout, show, *, api, realtime, no_lookup):
            self.assertFalse(api)
            self.assertFalse(realtime)
            self.assertFalse(no_lookup)
            self.assertEqual((root / "question.txt").read_bytes(), b"Check both.")
            child.wait.side_effect = lambda timeout: self.assertTrue((root / "cancel").exists())
            raise SystemExit("timeout")
        with mock.patch.object(os, "environ", {"AIDES_DATA_DIR": "old", "API_KEY": "never inherit"}), \
             mock.patch.object(relay.home, "verified_binary", return_value="dummy"), \
             mock.patch.object(relay.shutil, "which", return_value="/fixture/node"), \
             mock.patch.object(relay.subprocess, "run") as mirror, \
             mock.patch.object(relay.subprocess, "Popen") as launch, \
             mock.patch.object(relay, "monitor", side_effect=stalled), self.assertRaises(SystemExit):
            launch.return_value.poll.return_value = None
            relay.run(args)
        launch.return_value.wait.assert_called_once()
        self.assertEqual(mirror.call_args.args[0][:3], relay.SANDBOX)
        cmd = launch.call_args.args[0]
        self.assertEqual(cmd[:4], ["/Users/yijiang/Desktop/aides/with-aides-lock", *relay.SANDBOX])
        self.assertIn("(deny network*)", cmd[3])
        self.assertIn("SubagentExchange/handoff", cmd)
        env = launch.call_args.kwargs["env"]
        self.assertEqual(env["AIDES_SUBAGENT_SOLO"], "1")
        self.assertEqual(env["AIDES_SUBAGENT_GRANTS"], "notes")
        self.assertNotIn("AIDES_SUBAGENT_REALTIME", env)
        self.assertNotIn("AIDES_SUBAGENT_NO_LOOKUP", env)
        self.assertEqual(env["AIDES_ENABLE_MLX"], "0")
        self.assertNotIn("AIDES_DATA_DIR", env)
        self.assertNotIn("API_KEY", env)
        self.assertEqual(env["TMPDIR"], env["AIDES_SUBAGENT_ROOT"] + "/")
        self.assertEqual(env["AIDES_REAL_COMPONENTS"], env["TMPDIR"] + "mirror")
        self.assertEqual(Path(env["HOME"]).parent, Path(env["TMPDIR"]))
        self.assertFalse(Path(env["TMPDIR"]).exists())


if __name__ == "__main__":
    main()
