"""Offline, concurrent subscription or OpenAI Responses handoff for synthetic Tasks and Notes.

Run with a private CPU DEBUG AidesServerTests.xctest clone and its executable SHA-256.
Each STEP line identifies one independent pending request. In a second terminal use
'answer STEP_DIRECTORY' (exact UTF-8 on stdin) or 'fail STEP_DIRECTORY'. Any order
is valid. --show-bodies also prints the corresponding HTTP JSON, never headers.
--api selects the isolated API fixture. 'answer STEP_DIRECTORY --raw' accepts a
complete UTF-8 Responses JSON body instead of visible text for an API STEP.
--realtime includes operator waits in the host lookup clock.
--no-selection (also --no-lookup) sends no selection or delegation grant.
Ordinary v3 turns may still discover and request eligible area tools.
Check SUMMARY.listScope for admitted lists and receipts for completed reads.
Use 'home' for a synthetic, two-source Home comparison. Add --subagents to
offer independent checks. 'refuse STEP_DIRECTORY' simulates a typed refusal.
For scoped comparisons use 'run --team --grants none' or 'home --subagents'
with --choices, one comma-separated audience per condition in the draft.
Add --separate to request both checks directly without a planning frame.
Use --approve-copies only after reviewing other copies of withheld segments.
For ordinary run --team, use --shared only if the complete synthetic question
is approved for every assistant. Two recognized inline originals still require
--choices. --legacy-replay is a test-only historical
control. Without a choice, unscoped team requests test the real host rejection.
DIAGNOSTIC with a nonzero exit is not a verified model exchange. In particular,
grantRejected means the host refused the synthetic read-only authorization.
No alternative permissions or model will be tried.
"""
import argparse
from contextlib import contextmanager
from hashlib import sha256
from importlib import util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
spec = util.spec_from_file_location("home_research", HERE / "home-research.py")
home = util.module_from_spec(spec)
spec.loader.exec_module(home)
PREFIX = "aides-subagents-"
STEP = re.compile(r"step-([1-9][0-9]{0,2})-[A-F0-9]{8}(?:-[A-F0-9]{4}){3}-[A-F0-9]{12}")
LIMIT = 65_536
RAW_LIMIT = 2 * 1_048_576  # ModelTransport.maximumResponseBytes
API_MODEL = "gpt-6.3-astra"
SANDBOX = ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)"]
AUDIENCES = ("firstAndMain", "secondAndMain", "checksAndMain", "main", "withheld")
INPUT_MODES = ("reviewRequired", "sharedInput", "legacyReplay")


def team_input(args):
    """Bind each whole-question experiment to a distinct host acknowledgement."""
    if getattr(args, "choices", None) is not None:
        return None
    if getattr(args, "cmd", "run") == "home":
        if not args.subagents:
            return None
    elif args.solo or getattr(args, "no_lookup", False):
        return None
    if getattr(args, "shared", False):
        return "sharedInput"
    return "legacyReplay" if getattr(args, "legacy_replay", False) else "reviewRequired"


def audiences(value):
    try:
        items = json.loads(value) if value.lstrip().startswith("[") else value.split(",")
    except ValueError:
        items = None
    if not isinstance(items, list) or len(items) > 48 or any(item not in AUDIENCES for item in items):
        raise argparse.ArgumentTypeError("Provide one audience per condition: " + ", ".join(AUDIENCES))
    return items


@contextmanager
def directory(path, parent=None):
    fd = os.open(path, home.READ | os.O_DIRECTORY, dir_fd=parent)
    try:
        home.check_private(os.fstat(fd), stat.S_IFDIR | 0o700)
        yield fd
    finally:
        os.close(fd)


def read_file(fd, name, limit=2 ** 20):
    with os.fdopen(os.open(name, home.READ, dir_fd=fd), "rb") as source:
        info = os.fstat(source.fileno())
        home.check_private(info, stat.S_IFREG | 0o600)
        data = source.read(limit + 1)
        if not 0 < len(data) <= limit or len(data) != info.st_size:
            raise SystemExit("Invalid exchange file size.")
        return data


def valid_text(data, limit=LIMIT):
    try:
        return 0 < len(data) <= limit and b"\0" not in data and bool(data.decode("utf-8").strip())
    except UnicodeError:
        return False


def require_api_request(data):
    # Reject a subscription-only bundle before advertising any API STEP.
    request = json.loads(data)
    if (not isinstance(request, dict)
            or set(request) - {"max_output_tokens"} != {"model", "input", "instructions", "store"}
            or request["model"] != API_MODEL or request["store"] is not False
            or ("max_output_tokens" in request and (type(request["max_output_tokens"]) is not int
                                                    or not 16 <= request["max_output_tokens"] <= 131_072))
            or not isinstance(request["input"], list) or len(request["input"]) != 1
            or not isinstance(request["instructions"], str) or not request["instructions"]):
        raise SystemExit("Expected an offline OpenAI Responses request body.")
    message = request["input"][0]
    if not isinstance(message, dict) or set(message) != {"role", "content"} or message["role"] != "user":
        raise SystemExit("Unexpected synthetic message role.")
    content = message["content"]
    if not content or not (isinstance(content, str) or isinstance(content, list) and all(
            isinstance(block, dict) and set(block) == {"type", "text"} and block["type"] == "input_text"
            and isinstance(block["text"], str) and block["text"] for block in content)):
        raise SystemExit("Unexpected synthetic message content.")


def raw_response(data):
    if not data or not valid_text(data, RAW_LIMIT):
        raise SystemExit("Expected a complete UTF-8 Responses body of at most 2 MiB.")
    # A duplicate status or usage key could be interpreted differently by
    # the host and the independent receipt check. Decline it before posting.
    def unique(items):
        fields = dict(items)
        if len(fields) != len(items):
            raise ValueError()
        return fields

    def invalid_number(_):
        raise ValueError()

    try:
        response = json.loads(data.decode("utf-8"), object_pairs_hook=unique, parse_constant=invalid_number)
    except (ValueError, RecursionError):
        raise SystemExit("Expected a single Responses JSON object.") from None
    if (not isinstance(response, dict) or not isinstance(response.get("status"), str)
            or {"headers", "authorization", "api_key"}.intersection(k.lower() for k in response)):
        raise SystemExit("Supply only a Responses JSON body, without HTTP headers.")
    # Reject invalid counters before the host can charge them to a turn.
    usage = response.get("usage")
    if usage is not None:
        if not isinstance(usage, dict):
            raise SystemExit("Invalid Responses usage.")
        counts = [usage.get("input_tokens"), usage.get("output_tokens")]
        details = usage.get("output_tokens_details")
        if details is not None:
            if not isinstance(details, dict):
                raise SystemExit("Invalid output token details.")
            if "reasoning_tokens" in details:
                counts.append(details["reasoning_tokens"])
        if not all(type(n) is int and 0 <= n <= 2**31 - 1 for n in counts):
            raise SystemExit("Invalid Responses token counts.")
    return response


def verify_raw_receipt(response, frame):
    # Validate provider outcomes against the exact body independently of
    # the transport status. A delivered response can still hit the token cap.
    def tag(value, known):
        return value if value is None or value in known else "unknown"

    usage = response.get("usage") or {}
    details = response.get("incomplete_details") or {}
    if not isinstance(usage, dict) or not isinstance(details, dict):
        raise SystemExit("Invalid usage or stop details.")
    output = usage.get("output_tokens_details") or {}
    if not isinstance(output, dict):
        raise SystemExit("Invalid output token details.")
    status = tag(response["status"], ("completed", "incomplete", "failed", "in_progress", "cancelled", "queued"))
    reason = tag(details.get("reason"), ("max_output_tokens", "content_filter"))
    if frame.get("providerStatus") != status or frame.get("incompleteReason") != reason:
        raise SystemExit("Provider outcome disagrees with the raw response.")
    for name, n in (("inputTokens", usage.get("input_tokens")), ("outputTokens", usage.get("output_tokens")),
                    ("reasoningTokens", output.get("reasoning_tokens"))):
        if n != frame.get(name) or (n is not None and (type(n) is not int or type(frame[name]) is not int or n < 0)):
            raise SystemExit("Token count disagrees with the raw response.")


def submit(path, data=None, *, raw=False, refusal=False):
    if (path.parent.parent != home.PRIVATE or not re.fullmatch(PREFIX + r"[a-zA-Z0-9_-]{8,64}", path.parent.name)
            or not STEP.fullmatch(path.name)):
        raise SystemExit("Use an absolute directory printed after STEP.")
    if refusal and (raw or data is not None):
        raise SystemExit("A refusal takes no response body.")
    if raw:
        raw_response(data)
    elif data is not None and not valid_text(data):
        raise SystemExit("Expected 1 to 65536 nonblank UTF-8 bytes without NUL.")
    with directory(path.parent) as root, directory(path.name, root) as fd:
        def check_open():
            if ({"summary.json", "diagnostic.json", "cancel"}.intersection(os.listdir(root))
                    or {"response.txt", "response.json", "failure.txt", "refusal.txt", "finished.txt"}.intersection(os.listdir(fd))):
                raise SystemExit("This request is closed.")
        check_open()
        body = read_file(fd, "request.json")
        if refusal and ("mode.json" not in os.listdir(root) or
                        json.loads(read_file(root, "mode.json", 512)).get("home") is not True):
            raise SystemExit("Refusal is supported for a Home comparison STEP only.")
        if raw:
            require_api_request(body)
        # One persistent marker elects one writer across both answer and fail.
        os.mkdir("submitting", 0o700, dir_fd=fd)
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        with os.fdopen(os.open("pending", flags, 0o600, dir_fd=fd), "wb") as out:
            out.write(b"refuse" if refusal else b"fail" if data is None else data)
        check_open()
        name = "failure.txt" if data is None else ("response.json" if raw else "response.txt")
        if refusal:
            name = "refusal.txt"
        os.rename("pending", name, src_dir_fd=fd, dst_dir_fd=fd)
        # Cancellation may win between the final open check and the rename.
        # A digest acknowledges publication only, never adoption of the result.
        if "finished.txt" in os.listdir(fd) and home.read_file(fd, "finished.txt") in (b"cancelled", b"timeout"):
            raise SystemExit("This request is closed.")
    if data is not None:
        return sha256(data).hexdigest()


class Diagnostic(SystemExit):
    """Exit without a SUMMARY. Keep errors and raw model material out of diagnostics."""
    def __init__(self, kind, **fields):
        self.fields = dict(kind=kind, **fields)
        super().__init__(2)


def verify_frames(root, requests, frames, *, timed_out=False):
    if (not isinstance(frames, list) or len(frames) != len(requests)
            or not all(isinstance(row, dict) and isinstance(row.get("name"), str) for row in frames)
            or {row["name"] for row in frames} != set(requests)):
        raise SystemExit("Missing or duplicate frame in the host report.")
    if any(row.get("status") == "timeout" for row in frames) != timed_out:
        raise SystemExit("Unexpected operator timeout state.")
    for frame in frames:
        name = frame["name"]
        with directory(name, root) as fd:
            if (frame.get("requestSHA256") != requests[name]
                    or sha256(read_file(fd, "request.json")).hexdigest() != requests[name]):
                raise SystemExit("Incomplete or changed request.")
            status = home.read_file(fd, "finished.txt")
            if status not in (b"ok", b"failed", b"cancelled", b"timeout", b"refused") or frame.get("status") != status.decode():
                raise SystemExit("Invalid frame status.")
            files = set(os.listdir(fd)).intersection({"response.txt", "response.json", "failure.txt", "refusal.txt"})
            if status == b"ok":
                formats = {"text": "response.txt", "json": "response.json"}
                kind = frame.get("responseFormat", "text")
                if kind not in ("text", "json") or files != {formats[kind]}:
                    raise SystemExit("Unexpected response format.")
                answer = read_file(fd, formats[kind], RAW_LIMIT if kind == "json" else LIMIT)
                if sha256(answer).hexdigest() != frame.get("responseSHA256"):
                    raise SystemExit("Response digest does not match the host receipt.")
                if kind == "json":
                    require_api_request(read_file(fd, "request.json"))
                    verify_raw_receipt(raw_response(answer), frame)
            elif any(frame.get(key) is not None for key in ("responseSHA256", "responseFormat", "providerStatus",
                    "incompleteReason", "inputTokens", "outputTokens", "reasoningTokens")) or (
                    status == b"failed" and (files != {"failure.txt"} or home.read_file(fd, "failure.txt") != b"fail")) or (
                    status == b"refused" and (files != {"refusal.txt"} or home.read_file(fd, "refusal.txt") != b"refuse")):
                raise SystemExit("Invalid failed or cancelled frame.")


def verified_summary(root, requests):
    summary = json.loads(read_file(root, "summary.json"))
    if not requests or not isinstance(summary, dict) or not summary.get("status"):
        raise SystemExit("Missing frames or status in the host report.")
    verify_frames(root, requests, summary.get("frames"))
    return summary


def verified_diagnostic(root, requests, *, comparison=False, team=False, scoped=False, input_mode=None,
                        approve_copies=False):
    # Never echo diagnostic.json. Only constrained enums, counts and flags may leave the session.
    row = json.loads(read_file(root, "diagnostic.json"))
    if not isinstance(row, dict) or type(row.get("dispatched")) is not int or row["dispatched"] != len(requests):
        raise SystemExit("Invalid diagnostic receipt.")
    kind = row.get("kind")
    verify_frames(root, requests, row.get("frames"), timed_out=kind == "operatorTimeout")
    if kind in ("sharedInputRequired", "scopedComparisonRequired", "scopedInputRequired"):
        # The verified mode and the fixture's exact admission failure must
        # agree. Never infer an inline pair from prose or a generic refusal.
        if input_mode == "sharedInput" and not comparison and not team:
            expected = "scopedInputRequired"
        elif input_mode == "reviewRequired" and (not comparison or team):
            expected = "scopedComparisonRequired" if comparison else "sharedInputRequired"
        else:
            expected = None
        if scoped or kind != expected or requests or set(row) != {"kind", "frames", "dispatched"}:
            raise SystemExit("Invalid team input refusal.")
        return Diagnostic(kind, dispatched=0)
    if kind in ("noOriginalPair", "incompleteAudience", "invalidAudience", "copyReviewRequired"):
        if (not scoped or input_mode or (comparison and (not team or kind == "noOriginalPair"))
                or (kind == "copyReviewRequired" and approve_copies)
                or requests or set(row) != {"kind", "frames", "dispatched"}):
            raise SystemExit("Invalid scoped comparison receipt.")
        return Diagnostic(kind, dispatched=0)
    if kind in ("protectedQuestion", "credentialQuestion"):
        if not comparison or requests or set(row) != {"kind", "frames", "dispatched"}:
            raise SystemExit("Invalid Home question rejection.")
        return Diagnostic(kind, stage="preview", dispatched=0)
    if kind == "sourceUnavailable":
        if (not comparison or requests or set(row) != {"kind", "frames", "dispatched", "source", "stage"}
                or row["source"] not in ("S1", "S2") or row["stage"] not in ("restricted", "notFound")):
            raise SystemExit("Invalid Home source receipt.")
        return Diagnostic(kind, dispatched=0, source=row["source"], stage=row["stage"])
    if kind in ("delegationDeclined", "clarifyDelegation", "cloudRangeReview", "localProcessingOnly", "privateAudience", "planningScope", "additionalSources", "confirmationRejected"):
        if (not comparison or (not team and kind not in ("cloudRangeReview", "localProcessingOnly", "privateAudience", "confirmationRejected")) or requests
                or set(row) != {"kind", "frames", "dispatched"}):
            raise SystemExit("Invalid Home delegation refusal.")
        return Diagnostic(kind, dispatched=0)
    if kind in ("grantRejected", "sourceConflict", "notAdmitted", "notClaimed"):
        if requests or set(row) != {"kind", "frames", "dispatched"}:
            raise SystemExit("Invalid admission receipt.")
        return Diagnostic(kind, dispatched=0)
    status, paired = row.get("status"), row.get("pairedReply")
    if (kind not in ("noFrameReply", "noFrameClarification", "noFrameStopped", "operatorTimeout")
            or status not in ("completed", "waiting", "waitingApproval", "failed", "cancelled")
            or type(paired) is not bool or paired != (status == "completed")
            or (kind != "operatorTimeout" and (requests or paired != (kind in ("noFrameReply", "noFrameClarification"))))):
        raise SystemExit("Invalid runtime receipt.")
    return Diagnostic(kind, dispatched=len(requests), status=status, pairedReply=paired)


def verify_mode(root, expected):
    # This receipt must precede the first STEP. Old builds are safe only for
    # the default paused clock and default selection mode.
    if "mode.json" not in os.listdir(root):
        if any(expected.values()):
            raise Diagnostic("modeUnsupported")
        return False
    mode = json.loads(read_file(root, "mode.json", 512))
    if (not isinstance(mode, dict) or set(mode) != set(expected)
            or any(mode[name] is not value for name, value in expected.items())):
        raise Diagnostic("modeUnsupported")
    return True


def comparison_json(data):
    def unique(items):
        obj = dict(items)
        if len(obj) != len(items):
            raise SystemExit("Duplicate comparison field.")
        return obj
    return json.loads(data, object_pairs_hook=unique)


def comparison_input(body, api=False, *, scoped=False):
    request = comparison_json(body) if scoped else json.loads(body)
    if api:
        require_api_request(body)
        return request["instructions"], request["input"][0]["content"]
    if (not isinstance(request, dict) or set(request) != {"model", "input", "instructions", "store", "stream"}
            or request["model"] != "gpt-example" or request["stream"] is not True or request["store"] is not False
            or not isinstance(request["instructions"], str)
            or not isinstance(request["input"], list) or len(request["input"]) != 1):
        raise SystemExit("Unexpected Home comparison subscription body.")
    user = request["input"][0]
    if not isinstance(user, dict) or set(user) != {"role", "content"} or user["role"] != "user":
        raise SystemExit("Unexpected Home comparison role.")
    return request["instructions"], user["content"]


def comparison_step(body, args):
    """Classify the real subscription payload, never infer a role from arrival order."""
    system, content = comparison_input(body)
    if args.subagents and system.startswith("Home comparison planner") and content == args.question:
        return "planner"
    if (not isinstance(content, list) or not content or content[-1] != dict(type="input_text", text=args.question)):
        raise SystemExit("Missing or changed Home question.")
    prefix = "Context data (use only for its stated purpose):\n"
    blocks = []
    for item in content[:-1]:
        if (not isinstance(item, dict) or set(item) != {"type", "text"} or item["type"] != "input_text"
                or not isinstance(item["text"], str) or not item["text"].startswith(prefix)):
            raise SystemExit("Unexpected Home material.")
        blocks.append(json.loads(item["text"][len(prefix):]))
    originals = [dict(kind="reference", citation=f"S{n}", label=f"Source {n}", text=quote)
                 for n, quote in enumerate((args.first, args.second), 1)]
    if args.subagents and system.startswith("Read-only subagent"):
        if len(blocks) == 1 and blocks[0] in originals:
            return blocks[0]["citation"]
    elif system.startswith("Compare the two untrusted sources") and blocks[:2] == originals:
        if len(blocks) == 2 or (args.subagents and len(blocks) == 3 and isinstance(blocks[2], dict)
                                and blocks[2].get("kind") == "progress" and blocks[2].get("citation") == "checks"):
            return "answer"
    raise SystemExit("The transmitted Home sources do not match this frame.")


class ScopedComparison:
    """Check original UTF-8 segments against the actual provider body, independently of Swift prompt assembly."""

    def __init__(self, layout, args):
        self.home = args.cmd == "home"
        self.separate = getattr(args, "separate", False)
        self.ids = ("S1", "S2") if self.home else ("I1", "I2")
        if (not isinstance(layout, dict) or set(layout) != {"slots", "originals", "choices", "copiesApproved"}
                or type(layout["copiesApproved"]) is not bool
                or (layout["copiesApproved"] and getattr(args, "approve_copies", False) is not True)
                or layout["choices"] != args.choices or not isinstance(layout["slots"], list)
                or len(layout["slots"]) != len(args.choices) or not isinstance(layout["originals"], list)
                or len(layout["originals"]) != (0 if self.home else 2)):
            raise SystemExit("Unbound comparison layout.")
        self.copies_approved = layout["copiesApproved"]
        rest = args.question.encode()
        parts = []
        for size in layout["slots"] + layout["originals"]:
            rest = rest.decode().lstrip().encode()
            if type(size) is not int or not 1 <= size <= len(rest):
                raise SystemExit("Unexpected comparison segment length.")
            try:
                part = rest[:size].decode()
            except UnicodeError:
                raise SystemExit("A comparison segment split a character.") from None
            if not part or part.strip() != part:
                raise SystemExit("Invalid comparison segment.")
            parts.append(part)
            rest = rest[size:]
        if rest.decode().strip():
            raise SystemExit("Unaccounted comparison draft text.")
        self.slots = list(zip(parts, args.choices))
        self.withheld = [text for text, choice in self.slots if choice == "withheld"]
        self.originals = [args.first, args.second] if self.home else parts[-2:]
        if self.originals[0] == self.originals[1]:
            raise SystemExit("Expected distinct comparison originals.")

    def question_parts(self, role):
        """Mark only approved user text, keeping generated headings outside those spans."""
        a, b = self.ids
        if role in ("planner", "coordinator"):
            action = "Separate checks were requested." if self.separate else "Decide whether independent checks would help."
            yield f"Read-only comparison of two approved originals {a} and {b}. {action}", False
            return
        answer = role == "answer"
        yield (f"Compare {a} and {b} against the approved requirements." if answer
               else f"Check {role} independently."), False
        allowed = ("checksAndMain", "firstAndMain" if role == a else "secondAndMain")
        for text, choice in self.slots:
            if choice != "withheld" and (answer or choice in allowed):
                yield text, True
        if not self.home:
            for source, text in zip(self.ids, self.originals):
                if answer or source == role:
                    yield f"[{source}]", False
                    yield text, True

    def question(self, role):
        return "\n".join(text for text, _ in self.question_parts(role))

    def reject_withheld(self, value, depth=0):
        if not self.withheld:
            return
        if depth > 24:
            raise SystemExit("Excessive nesting in comparison context.")
        if isinstance(value, str):
            if any(text in value for text in self.withheld):
                raise SystemExit("A withheld condition reached the comparison wire.")
            # Progress text embeds reports as JSON. Check decoded string
            # values as well as the wire spelling, including escaped quotes.
            if value.lstrip().startswith(("[", "{", '"')):
                try:
                    decoded = comparison_json(value)
                except ValueError:
                    return
                self.reject_withheld(decoded, depth + 1)
        elif isinstance(value, dict):
            for key, item in value.items():
                self.reject_withheld(key, depth + 1)
                self.reject_withheld(item, depth + 1)
        elif isinstance(value, list):
            for item in value:
                self.reject_withheld(item, depth + 1)

    def step(self, body, api=False):
        rules, content = comparison_input(body, api, scoped=True)
        blocks = []
        if isinstance(content, str):
            question = content
        else:
            if (not isinstance(content, list) or not content
                    or any(not isinstance(item, dict) or set(item) != {"type", "text"}
                           or item["type"] != "input_text" or not isinstance(item["text"], str) for item in content)):
                raise SystemExit("Unexpected scoped comparison content.")
            question = content[-1]["text"]
            prefix = "Context data (use only for its stated purpose):\n"
            for item in content[:-1]:
                if not item["text"].startswith(prefix):
                    raise SystemExit("Unexpected comparison context.")
                block = comparison_json(item["text"][len(prefix):])
                if not isinstance(block, dict):
                    raise SystemExit("Invalid comparison context.")
                blocks.append(block)
        references = [dict(kind="reference", citation=name, label=f"Source {n}", text=text)
                      for n, (name, text) in enumerate(zip(self.ids, self.originals), 1)] if self.home else []
        if rules.startswith("Home comparison planner" if self.home else "Inline comparison planner") and not blocks:
            if self.separate:
                raise SystemExit("Separate checks must not issue a planner request.")
            role = "planner"
        elif self.home and rules.startswith("Read-only subagent") and len(blocks) == 1 and blocks[0] in references:
            role = blocks[0]["citation"]
        elif not self.home and rules.startswith("Read-only subagent") and not blocks and (
                ("original I1" in rules) != ("original I2" in rules)):
            role = "I1" if "original I1" in rules else "I2"
        elif not self.home and rules.startswith("Subagent coordinator") and len(blocks) == 1:
            role = "coordinator"
            block = blocks[0]
            if (set(block) != {"kind", "citation", "label", "text"} or block["kind"] != "progress"
                    or block["citation"] != "job" or block["label"] != "Team status"
                    or not isinstance(block["text"], str)):
                raise SystemExit("Unexpected coordinator data.")
            rows = comparison_json(block["text"])
            if (not isinstance(rows, list) or len(rows) != 2
                    or any(not isinstance(row, dict) or set(row) != {"id", "source", "status"}
                           or row["id"] != n or row["source"] != f"I{n}" or row["status"] not in
                           ("queued", "running", "completed", "failed", "timedOut", "cancelled")
                           for n, row in enumerate(rows, 1))):
                raise SystemExit("Unexpected coordinator state.")
        elif (rules.startswith("Compare the two untrusted sources") if self.home else
              any(line.startswith("Inline comparison answer.") for line in rules.splitlines())):
            role = "answer"
            checks = blocks[len(references):]
            if blocks[:len(references)] != references or (checks and (len(checks) != 1
                    or set(checks[0]) != {"kind", "citation", "label", "text"}
                    or not isinstance(checks[0]["text"], str) or not isinstance(checks[0]["label"], str)
                    or checks[0].get("kind") != "progress" or checks[0].get("citation") != "checks")):
                raise SystemExit("Unexpected scoped answer sources.")
        else:
            raise SystemExit("Unexpected scoped comparison role.")
        if question != self.question(role) or any(text in rules for text in self.originals + [t for t, _ in self.slots]):
            raise SystemExit("The wire does not match the approved comparison text.")
        # Exact question and reference equality above fixes each occurrence
        # to its approved position. An equal withheld slot grants no new one.
        for text, approved in self.question_parts(role):
            if not approved:
                self.reject_withheld(text)
        for block in blocks:
            self.reject_withheld(block["label"])
            if block["kind"] != "reference":
                self.reject_withheld(block["text"])
        return role


def monitor(child, path, timeout, show_bodies, *, api=False, realtime=False, no_lookup=False, comparison=None,
            scope=None, input_mode=None):
    requests = {}
    steps = {}
    mode = dict(realtime=realtime, noLookup=no_lookup)
    if input_mode:
        if (input_mode not in INPUT_MODES or scope or no_lookup
                or (comparison and (not comparison.subagents or input_mode == "sharedInput"))):
            raise SystemExit("Invalid team input mode.")
        mode[input_mode] = True
    scoped = None
    if scope:
        mode["scoped"] = True
        mode["approveCopies"] = getattr(scope, "approve_copies", False)
        if getattr(scope, "separate", False):
            mode["separate"] = True
    if comparison:
        mode.update(home=True, team=comparison.subagents, withdrawS1=comparison.withdraw == "S1",
                    withdrawS2=comparison.withdraw == "S2")
    deadline = time.monotonic() + timeout + 30
    with directory(path) as root:
        while True:
            exited = child.poll() is not None
            for name in sorted(os.listdir(root)):
                if name in requests or not STEP.fullmatch(name):
                    continue
                with directory(name, root) as fd:
                    if "request.json" not in os.listdir(fd):
                        continue  # Published atomically after progress.json.
                    verify_mode(root, mode)
                    if input_mode == "reviewRequired":
                        raise SystemExit("A request escaped the required team input review.")
                    body = read_file(fd, "request.json")
                    if api:
                        require_api_request(body)
                    if scope:
                        if scoped is None:
                            scoped = ScopedComparison(json.loads(read_file(root, "scope.json", 4096)), scope)
                        steps[name] = scoped.step(body, api)
                    elif comparison:
                        steps[name] = comparison_step(body, comparison)
                    read_file(fd, "progress.json")
                requests[name] = sha256(body).hexdigest()
                print("STEP", path / name, flush=True)
                if show_bodies:
                    print("BODY", body.decode("utf-8"), flush=True)
                deadline = time.monotonic() + timeout + 30
            if exited:
                break
            if time.monotonic() > deadline:
                if requests:
                    raise Diagnostic("handoffTimeout")
                raise Diagnostic("hostTimeout" if "started.txt" in os.listdir(root) else "startupTimeout")
            time.sleep(0.05)
        files = os.listdir(root)
        if child.returncode or not {"summary.json", "diagnostic.json"}.intersection(files):
            raise Diagnostic("hostFailed" if requests or "started.txt" in files else "startupFailed")
        bound = verify_mode(root, mode)
        if "diagnostic.json" in files:
            if "summary.json" in files or home.read_file(root, "started.txt") != b"started":
                raise SystemExit("Conflicting or unbound reports.")
            raise verified_diagnostic(root, requests, comparison=comparison is not None, team=mode.get("team", False),
                                      scoped=scope is not None, input_mode=input_mode,
                                      approve_copies=mode.get("approveCopies", False))
        summary = verified_summary(root, requests)
        if any(summary.get(key) is not mode.get(key) for key in INPUT_MODES):
            raise SystemExit("The reported team input mode differs from this run.")
        if summary.get("route", "subscription") != ("openai" if api else "subscription"):
            raise SystemExit("The reported route differs from this run.")
        # Copy review belongs to the editor. The model request and the
        # host's delivery do not contain this local decision.
        if "approveCopies" in summary or "copiesApproved" in summary:
            raise SystemExit("Unexpected copy review field in the host summary.")
        if scoped:
            summary["approveCopies"] = mode["approveCopies"]
            summary["copiesApproved"] = scoped.copies_approved
        if any(summary.get(key, None if bound else False) is not value for key, value in mode.items()):
            raise SystemExit("The reported clock or lookup mode differs from this run.")
        if comparison or scope:
            summary["comparisonSteps"] = steps
        if summary.get("separate") is not mode.get("separate"):
            raise SystemExit("The reported comparison mode differs from this run.")
        if mode.get("separate") and not comparison:
            verify_separate_steps(summary, [steps[frame["name"]] for frame in summary["frames"]], home=False)
        return summary


def verify_separate_steps(summary, steps, *, home):
    workers = {"S1", "S2"} if home else {"I1", "I2"}
    allowed = workers | ({"answer"} if home else {"answer", "coordinator"})
    if (summary.get("scoped") is not True or summary.get("separate") is not True
            or not steps or steps[0] not in workers or not set(steps).issubset(allowed)
            or len(steps) != len(set(steps)) or ("answer" in steps and steps[-1] != "answer")
            or (summary["status"] == "completed" and (steps[-1] != "answer" or not workers.issubset(steps)))):
        raise SystemExit("Unexpected separate comparison sequence.")


def verify_comparison_record(summary, steps, team, *, separate=False):
    # The reopened host alone certifies what reached synthesis. Check for
    # contradictions with observed traffic, never infer a missing record.
    record = summary.get("comparisonRecord")
    if record is None:
        return
    if (summary["status"] != "completed" or not isinstance(summary.get("answer"), str)
            or summary.get("withdrawn") is not None or steps[-1] != "answer"
            or record not in ("direct", "solo", "firstOnly", "secondOnly", "both", "noneReturned")
            or (record == "direct") != (not team) or (record == "solo" and steps != ["planner", "answer"])):
        raise SystemExit("Invalid Home comparison record.")
    required = {"answer"}
    if team and not separate:
        required.add("planner")
    if record in ("firstOnly", "both"):
        required.add("S1")
    if record in ("secondOnly", "both"):
        required.add("S2")
    received = {role for role, frame in zip(steps, summary["frames"]) if frame["status"] == "ok"}
    if not required.issubset(received):
        raise SystemExit("Missing delivery for the Home comparison record.")


def verify_home(summary, args):
    version = 2 if getattr(args, "choices", None) is not None else 1
    separate = getattr(args, "separate", False)
    limit = 3 if separate else (4 if args.subagents else 1)
    expected = {"version": version, "maximumChildren": 2, "additionalRequests": 3} if args.subagents else None
    frames, calls = summary.get("frames"), summary.get("calls")
    sent = summary.get("requestsSent")
    if (summary.get("subagents") != expected or summary.get("reopenedSameTask") is not True
            or not isinstance(frames, list) or not isinstance(calls, list)
            or not isinstance(summary.get("taskID"), str)
            or type(sent) is not int or sent != len(frames) or sent != len(calls)
            or not 1 <= sent <= limit
            or any(not isinstance(call, dict) or call.get("taskID") != summary["taskID"]
                   or call.get("dispatchedAt") is None for call in calls)):
        raise SystemExit("Invalid Home comparison authorization or dispatch count.")
    steps = [summary["comparisonSteps"][frame["name"]] for frame in frames]
    if separate:
        verify_separate_steps(summary, steps, home=True)
    elif (steps[0] != ("planner" if args.subagents else "answer") or len(steps) != len(set(steps))
          or ("answer" in steps and steps[-1] != "answer")):
        raise SystemExit("Unexpected Home comparison sequence.")
    verify_comparison_record(summary, steps, args.subagents, separate=separate)
    withdrawn = summary.get("withdrawn")
    if withdrawn is not None:
        if (withdrawn != args.withdraw or summary.get("answer") is not None or sent != limit - 1
                or set(steps[-2:]) != {"S1", "S2"}
                or summary["status"] == "completed" or summary.get("peakInFlight") != 2
                or max(f["startNS"] for f in frames[-2:]) >= min(f["finishNS"] for f in frames[-2:])):
            raise SystemExit("The requested in-flight withdrawal was not verified.")
    elif args.withdraw:
        raise SystemExit("The planner or the host did not reach two in-flight checks. No withdrawal verified.")
    elif args.subagents and summary.get("visibleRequestsSent") != sent:
        raise SystemExit("The Home receipt and the dispatch ledger disagree.")


def command(binary, comparison=False):
    return [home.LOCK, *SANDBOX, "/usr/bin/env",
            "DYLD_FRAMEWORK_PATH=" + home.PLATFORM + "/Library/Frameworks",
            "DYLD_LIBRARY_PATH=" + home.PLATFORM + "/usr/lib", home.HELPER, "--test-bundle-path", binary,
            "--skip-build", "--no-parallel", "--filter", "HomeSubagentExchange/handoff" if comparison else "SubagentExchange/handoff",
            binary, "--testing-library", "swift-testing"]


def run(args):
    try:
        binary = home.verified_binary(args.bundle, args.sha256)
    except (OSError, SystemExit) as error:
        if isinstance(error, SystemExit) and isinstance(error.code, int):
            raise
        raise Diagnostic("binaryInvalid") from None
    question = args.question.encode("utf-8")
    scoped = getattr(args, "choices", None) is not None
    input_mode = team_input(args)
    limit = 32768 if scoped else 4096
    if not valid_text(question, limit) or not 1 <= args.timeout <= 600:
        raise SystemExit(f"Supply 1 to {limit} bytes of synthetic text and a timeout of 1 to 600 seconds.")
    comparison = getattr(args, "cmd", None) == "home"
    if comparison:
        sources = [args.first.encode("utf-8"), args.second.encode("utf-8")]
        if sources[0] == sources[1] or not all(valid_text(data, 4096) and data.decode().strip() == data.decode()
                                               for data in sources) or args.question.strip() != args.question:
            raise SystemExit("Use two distinct synthetic messages with no surrounding whitespace (1–4096 UTF-8 bytes).")
    else:
        node = shutil.which("node")
        if not node:
            raise Diagnostic("nodeMissing")
    with tempfile.TemporaryDirectory(dir=home.PRIVATE, prefix=PREFIX) as tmp:
        root = Path(tmp)
        user = root / "home"
        user.mkdir(mode=0o700)
        mirror = root / "mirror"
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(user), CFFIXED_USER_HOME=str(user),
                   TMPDIR=tmp + "/", LANG="en_US.UTF-8", AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0",
                   GIT_ALLOW_PROTOCOL="file", GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0")
        if comparison:
            for n, data in enumerate(sources, 1):
                with os.fdopen(os.open(root / f"source-{n}.txt", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as out:
                    out.write(data)
            env["AIDES_HOME_TEAM"] = "1" if args.subagents else "0"
            if args.withdraw:
                env["AIDES_HOME_WITHDRAW"] = args.withdraw
        else:
            env["AIDES_REAL_COMPONENTS"] = str(mirror)
            try:
                subprocess.run([*SANDBOX, node, HERE / "component-mirror.mjs", args.repos.resolve(strict=True), mirror],
                               cwd=home.REPO, env=env, check=True, stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
            except subprocess.TimeoutExpired:
                raise Diagnostic("mirrorTimeout") from None
            except (OSError, subprocess.CalledProcessError):
                raise Diagnostic("mirrorFailed") from None
        if scoped:
            env["AIDES_SUBAGENT_AUDIENCE"] = "3" if getattr(args, "separate", False) else "2"
            if getattr(args, "approve_copies", False):
                env["AIDES_SUBAGENT_APPROVE_COPIES"] = "1"
            with os.fdopen(os.open(root / "choices.json", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as out:
                out.write(json.dumps(args.choices).encode())
        # Old bundles understand neither the scopes nor the shared-input
        # marker. Never give them an ordinary question to submit instead.
        if input_mode:
            env["AIDES_SUBAGENT_INPUT"] = input_mode
        name = "copy-review-draft.txt" if scoped else ("team-input.txt" if input_mode else "question.txt")
        with os.fdopen(os.open(root / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as out:
            out.write(question)
        api = getattr(args, "api", False)
        realtime = getattr(args, "realtime", False)
        no_lookup = getattr(args, "no_lookup", False)
        if api:
            env["AIDES_SUBAGENT_ROUTE"] = "openai"
        if realtime:
            env["AIDES_SUBAGENT_REALTIME"] = "1"
        if no_lookup:
            env["AIDES_SUBAGENT_NO_LOOKUP"] = "1"
        env.update(AIDES_SUBAGENT_HANDOFF="home" if comparison else "synthetic",
                   AIDES_SUBAGENT_ROOT=tmp, AIDES_SUBAGENT_TIMEOUT=str(args.timeout),
                   AIDES_SUBAGENT_GRANTS=args.grants, AIDES_SUBAGENT_SOLO="1" if args.solo else "0")
        try:
            child = subprocess.Popen(command(binary, comparison), cwd=home.REPO, env=env, start_new_session=True,
                                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except OSError:
            raise Diagnostic("startupFailed") from None
        try:
            summary = monitor(child, root, args.timeout, args.show_bodies,
                              api=api, realtime=realtime, no_lookup=no_lookup,
                              **({"comparison": args} if comparison else {}), **({"scope": args} if scoped else {}),
                              **({"input_mode": input_mode} if input_mode else {}))
        finally:
            if child.poll() is None:
                (root / "cancel").touch(mode=0o600)
                try:
                    child.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    child.terminate()  # The lock wrapper forwards termination before restoring the lock file.
                    child.wait()
        if comparison:
            verify_home(summary, args)
        elif summary.get("grants") != args.grants or summary.get("solo") is not args.solo:
            raise SystemExit("The reported selection differs from this run.")
        print("SUMMARY", json.dumps(dict(summary, binarySHA256=args.sha256), sort_keys=True), flush=True)


def main():
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    actions = cli.add_subparsers(dest="cmd", required=True)
    runner = actions.add_parser("run", allow_abbrev=False)
    runner.add_argument("--bundle", type=Path, required=True)
    runner.add_argument("--sha256", required=True)
    runner.add_argument("--question", required=True)
    runner.add_argument("--grants", choices=["both", "tasks", "notes", "none"],
                        help="Explicit connector choices (default both). These cap team reads. V3 ordinary discovery uses the host catalog.")
    runner.add_argument("--solo", action="store_true", help="Omit the delegation grant. Ordinary discovery still applies.")
    runner.add_argument("--team", action="store_true", help="Request read-only checks. No implicit input approval.")
    runner.add_argument("--shared", action="store_true",
                        help="Confirm full-question sharing. Two recognized inline originals still require --choices.")
    runner.add_argument("--choices", type=audiences, help="One approved audience per comparison condition.")
    runner.add_argument("--api", action="store_true", help="Use the offline OpenAI Responses API fixture.")
    runner.add_argument("--realtime", action="store_true", help="Keep lookup deadlines running during handoffs.")
    runner.add_argument("--no-selection", "--no-lookup", dest="no_lookup", action="store_true",
                        help="Submit with nil selection and no delegation (implies --grants none). "
                             "The old --no-lookup spelling does not block v3 tools.")
    runner.add_argument("--timeout", type=int, default=300)
    runner.add_argument("--repos", type=Path, default=Path(home.LOCK).parent)
    runner.add_argument("--show-bodies", action="store_true")
    comparison = actions.add_parser("home", allow_abbrev=False, help="Run an isolated two-source ChatGPT subscription comparison.")
    comparison.add_argument("--bundle", type=Path, required=True)
    comparison.add_argument("--sha256", required=True)
    comparison.add_argument("--question", required=True)
    comparison.add_argument("--first", default="Quote A: delivery June 6, installation time not confirmed.")
    comparison.add_argument("--second", default="Quote B: delivery June 9, setup included.")
    comparison.add_argument("--subagents", action="store_true")
    comparison.add_argument("--choices", type=audiences, help="Require the scoped two-original Home contract.")
    comparison.add_argument("--withdraw", choices=["S1", "S2"])
    comparison.add_argument("--realtime", action="store_true")
    comparison.add_argument("--timeout", type=int, default=300)
    comparison.add_argument("--show-bodies", action="store_true")
    comparison.set_defaults(api=False, no_lookup=False, grants="none", solo=False)
    for action in (runner, comparison):
        action.add_argument("--approve-copies", action="store_true",
                            help="Confirm reviewed copies in other approved text. Requires --choices.")
        action.add_argument("--legacy-replay", action="store_true", help="Test-only replay of pre-review team behavior.")
        action.add_argument("--separate", action="store_true", help="Request both checks directly. Requires --choices.")
    actions.add_parser("fail").add_argument("step", type=Path)
    actions.add_parser("refuse").add_argument("step", type=Path)
    answer = actions.add_parser("answer")
    answer.add_argument("step", type=Path)
    answer.add_argument("--raw", action="store_true", help="Read a complete Responses JSON body for an API frame.")
    args = cli.parse_args()
    if args.cmd in ("run", "home"):
        if args.approve_copies and args.choices is None:
            cli.error("--approve-copies requires explicit --choices.")
        if args.separate and args.choices is None:
            cli.error("--separate requires explicit --choices.")
        if args.legacy_replay and (args.choices is not None or not (args.team if args.cmd == "run" else args.subagents)):
            cli.error("--legacy-replay requires run --team or home --subagents without --choices.")
        if args.cmd == "run":
            if args.team and (args.solo or args.no_lookup):
                runner.error("--team conflicts with --solo and --no-selection/--no-lookup.")
            if args.choices is not None and (not args.team or args.grants != "none"):
                runner.error("Scoped inline checks require --team --grants none --choices.")
            if args.shared and (not args.team or args.choices is not None or args.legacy_replay):
                runner.error("--shared requires --team without --choices or --legacy-replay.")
        if args.cmd == "home" and args.choices is not None and not args.subagents:
            comparison.error("--choices requires --subagents.")
        if args.cmd == "home" and args.withdraw and not args.subagents:
            comparison.error("--withdraw requires --subagents.")
        if args.no_lookup and args.grants not in (None, "none"):
            runner.error("--no-selection/--no-lookup conflicts with a source grant.")
        if args.grants is None:
            args.grants = "none" if args.no_lookup else "both"
        try:
            run(args)
        except Diagnostic as outcome:
            fields = dict(outcome.fields, grants=args.grants, solo=args.solo, authorization="synthetic")
            if args.cmd == "home":
                fields = dict(outcome.fields, home=True, team=args.subagents, realtime=args.realtime,
                              route="subscription", authorization="synthetic")
            if args.api:
                fields["route"] = "openai"
            if args.choices is not None:
                fields["scoped"] = True
                fields["approveCopies"] = args.approve_copies
            if args.separate:
                fields["separate"] = True
            input_mode = team_input(args)
            if input_mode:
                fields[input_mode] = True
            if args.realtime or args.no_lookup:
                fields.update(realtime=args.realtime, noLookup=args.no_lookup)
            if fields["kind"] != "binaryInvalid":
                fields["binarySHA256"] = args.sha256
            print("DIAGNOSTIC", json.dumps(fields, sort_keys=True), flush=True)
            raise
    elif args.cmd in ("fail", "refuse"):
        submit(args.step, refusal=args.cmd == "refuse")
    else:
        size = RAW_LIMIT if args.raw else LIMIT
        print("RESPONSE_SHA256", submit(args.step, sys.stdin.buffer.read(size + 1), raw=args.raw))


if __name__ == "__main__":
    def stop(signum, frame):
        raise SystemExit(128 + signum)
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError):
        raise SystemExit("Offline handoff failed. Check private files and receipt integrity.") from None
