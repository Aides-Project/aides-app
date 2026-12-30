# Offline workspace walk

Use only invented conversations. This DEBUG receiver creates a temporary host with two paired test devices, a mock subscription, fixed earlier replies and a new empty destination chat. It uses the host's accepted message, frozen lookup scope, signed message addresses, read gateway, reply encoder, dispatch checks, call accounting and final reply commit. The local exchange replaces transport. No installed model, production account, workspace or network is needed.

The additional grant is **only simulated**. Production lookup consent alone does not authorize this catalog, counts, labels or cross-chat browsing. There is no app switch or production action. Do not pass a real workspace, secret or personal conversation to this test.

## Reproduce

At the matching isolated package root, run the checks with this command when a build is needed.

~~~sh
AIDES_ENABLE_MLX=0 /Users/yijiang/Desktop/aides/with-aides-lock swift test --disable-automatic-resolution -j 2 --no-parallel --filter WorkspaceWalkTests
~~~

Use a verified CPU DEBUG copy of AidesServerTests.xctest in its own private directory (0700). Set B to its canonical absolute path and H to the independently recorded SHA-256 of Contents/MacOS/AidesServerTests. The wrapper verifies both, runs the Swift Testing helper through the workspace lock and a deny-network sandbox, and does not build the package.

~~~sh
D=$(mktemp -d /private/tmp/aides-walk.XXXXXXXX)
cat > "$D/case.json" <<'JSON'
{
  "ask":"Which shade did I choose for the mural?",
  "chats":[
    {"key":"one","title":"Palette","turns":[["Entry hall uses ivory.","OK."]]},
    {"key":"two","title":"Palette","area":"Arts","project":"Summer",
     "turns":[["Window trim is grey.","OK."],["Choose amber for the mural.","Noted."]]},
    {"key":"three","title":"Excluded","restriction":"disabled","turns":[["Other topic.","OK."]]}
  ],
  "grant":{"version":"synthetic-workspace-v1","reviewedQuestion":"Which shade did I choose for the mural?","chats":["one","three","two"]},
  "window":16384,
  "scripts":["{\"action\":\"catalog\"}","{\"action\":\"read\",\"chat\":\"C2\",\"at\":\"C2.3\",\"limit\":1}","Amber (C2.3)."]
}
JSON
python3 -B scripts/continuity-eval/workspace_walk.py drive --case "$D/case.json" --bundle "$B" --sha256 "$H" --out "$D/trial"
~~~

The scripted example verifies wiring. Scripts supply raw response strings and fixed accounting values (11 input, 7 output). They do not measure autonomous choices. To inject independent decisions, omit the scripts key, start a fresh trial and keep it running. Only show the responder the current NN.request.json body. The containing directory, source file, scripts, withheld rows, result, host receipts and any grading data stay private to the controller. Never supply credentials or reasoning traces. In another shell, set D to the same directory, inspect the exact body, calculate its digest and submit one raw answer.

~~~sh
REQUEST_HASH=$(shasum -a 256 "$D/trial/00.request.json" | cut -d' ' -f1)
printf '%s' '{"action":"areas"}' > "$D/reply.txt"
python3 -B scripts/continuity-eval/workspace_walk.py respond --out "$D/trial" --step 0 \
  --request-sha256 "$REQUEST_HASH" --text-file "$D/reply.txt" --input-tokens 0 --output-tokens 0
~~~

Repeat with the new body and digest for step 1, 2 or 3. Zero usage means unmeasured in manual tests. The responder has ten minutes per step. Files are created only once. Requests use zero-based file numbers. Navigation receipts start at **one**, so after 1 continues the first navigation result.

## Contract

* The grant binds the exact UTF-8 question and an ordered set of chat keys. Select only the synthetic chats reviewed for this trial, including any intended user restriction. There is no natural-language range authorizer. Bounded questions requiring additional production review stop. The extra grant expires with the current attempt.
* Each source needs a unique key, a title and one or more user/assistant pairs. Omit area for unassigned chats. A project requires an area. Area names identify areas in the fixture and project names are scoped to one area. Titles need not be unique. Use 1–100 chats and at most 1,024 pairs total, up to 20,000 UTF-8 bytes per message, under the ordinary seed checks. Start new trials at `window` 16384. The other supported sizes are 32768 (unchanged default), 65536 and 131072. Size 8192 remains available for older replays.
* Permission controls use restriction values local, disabled, archived, forgotten and restricted. Local removes prior cloud approval on a seeded turn. Disabled pauses automatic memory. A single failed pair withholds that entire chat. Chats outside the grant, denied entries and areas with no visible chat produce no handles, names, body, skipped positions or counts. An empty visible directory says nothing about the rest of the workspace.
* A plain answer can stop immediately, ask for clarification or say that evidence is missing. An opening brace is reserved for a single JSON command. Extra keys, commands mixed with prose, invalid positions and stale continuations stop the attempt. There are at most three navigation actions followed by one final answer, under the current lookup step ceiling. Every dispatch uses the reply encoder, as in DialogueProbe, with all previous receipts and evidence retained. A request exceeding the measured host budget stops at fit without silently dropping earlier evidence.
* `{"action":"catalog"}` lists approved chats across groups. `{"action":"areas"}` lists visible groups. `{"action":"chats","area":"A1"}` requires a group already shown. Directory pages accept an optional limit of 1–40, default 20. Only chat rows include an individual message count and an address. Select by handle even when titles match.
* `{"action":"read","chat":"C2","at":"C2.3","limit":1,"bytes":4096}` reads at a position within a listed chat. Positions count individual messages from one. The optional limit is 1–8 messages (default 4). Optional bytes is 4–20000 UTF-8 bytes per page (default 4096). For long messages, choose a larger page or request the next page. End offsets are exclusive. Splits preserve UTF-8 boundaries.
* `{"action":"next","owner":"C2","after":2}` continues a receipt with next set to true. Use its exact owner and step. The host binds a single-use signed continuation to the task, attempt, approved snapshot, position, byte offset and page shape. A new command cannot supply or override the cursor. Use catalog → read → next for a long message or areas → chats → read for hierarchical selection.
* The latest covered and gaps fields describe complete and missing positions in listed chats. Partial messages remain gaps. directoryComplete covers the authorized visible catalog only. allVisibleRead additionally requires complete originals. A local result is evidence of a host read. Check the following request to prove delivery. No automatic comparison, correctness judgment or citation verification is performed.
* Set lookup to false to remove ordinary lookup permission. Set reopen to true to reopen the queued host before the first claim. Set change to revoke, withdraw, disable, forget, edit or restart and afterStep to a zero-based request number (default 0) to change the paired client, lookup permission, first visible chat, its last reply, or the active host after a proposal and before adoption. A mid-attempt restart reopens the stored call, then discards the extra in-process approval and cursor. No automatic retry follows.

Read result.json for stage, stopped, reopened, frames and any committed answer. Check each request, proposal and receipt separately. A successful harness exit means the result was recorded, including refusals. The isolated host data is removed when the test exits. Keep the private trial directory only as long as its synthetic evidence is needed.

## Native Responses control

The independent DEBUG scope revision `synthetic-workspace-responses-v1` switches from the text protocol above to an injected Responses exchange. Keep the question, selected keys and device identity frozen. The CLI is unchanged. For each step provide the **entire completed output array** as the text file, or a JSON string containing that array as one element of `scripts`. An incomplete or failed transport must not be converted into a completed array. The production dispatch replay has a separate driver for whole responses. No account or network is used by either local test.

The following Python fragment converts the scripted case above to two native steps and an answer.

~~~python
import json, sys
from pathlib import Path
story = json.loads(Path(sys.argv[1]).read_bytes())
story["grant"]["version"] = "synthetic-workspace-responses-v1"

def call(name, **args):
    return json.dumps([dict(type="function_call", name=name, status="completed",
                            call_id="op_" + name, arguments=json.dumps(args))])

story["scripts"] = [
    call("catalog", limit=20),
    call("read_pages", pages=[dict(chat=c, at=c+".1", limit=4, bytes=4096)
                              for c in ("C1", "C2")]),
    json.dumps([dict(type="message", role="assistant", status="completed",
                     content=[dict(type="output_text", text="Amber (C2.3).")])])
]
Path(sys.argv[2]).write_text(json.dumps(story))
~~~

Only displayed chat handles are available for reads. The host pairs every function with its output by call_id. A single request may group two or three distinct reads or resume two or three distinct cursors using next_pages. Each page consumes one of six operations, including directory pages, and gets its own one-based step. Use that step for after, independently of the model request number. Only the final page in a group describes the resulting coverage. All members are validated against the prior inventory before reading. A changed source or invalid cursor invalidates the entire group. A directory is for navigation. W citations record received text and its actual UTF-8 byte range. The extra grant remains confined to this fixture.
