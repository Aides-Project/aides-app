# Reviewed chat browsing replay

This CPU DEBUG driver uses a temporary workspace and two simulated clients. It exercises the dedicated one-turn chat selection, message route, queue, AgentRuntime and OpenAI Responses encoder. Earlier turns use fixed synthetic answers. The injected receiver returns only your supplied JSON. The wrapper runs the verified bundle under the package lock and a network-denying sandbox. Do not use personal data, real credentials or private reasoning.

Use the integrated checkout with the browse runtime and this test. Set `B` to a canonical absolute path to a verified copy of `AidesServerTests.xctest` in its own 0700 directory and `H` to the trusted SHA-256 of `Contents/MacOS/AidesServerTests`. The script does not compile the package.

~~~sh
umask 077
D=$(mktemp -d /private/tmp/aides-browse.XXXXXXXX)
T=scripts/continuity-eval/reviewed_browse.py
cat > "$D/case.json" <<'JSON'
{
  "ask":"Which shade did I choose for the mural?",
  "chats":[
    {"key":"studio","title":"Paint","area":"Exhibition","project":"Summer",
     "turns":[["Earlier sample.","OK."],["Choose amber for the mural.","Noted."]]},
    {"key":"other","title":"Paint","turns":[["Different room.","OK."]]}
  ],
  "grant":{"version":"synthetic-reviewed-browse-v1",
           "reviewedQuestion":"Which shade did I choose for the mural?",
           "chats":["studio"],"ranges":{"studio":[2,2]}},
  "lookup":true,"window":32768,"reopen":false,
  "scripts":[
    "[{\"type\":\"function_call\",\"status\":\"completed\",\"call_id\":\"call_a\",\"name\":\"catalog\",\"arguments\":\"{\\\"limit\\\":10}\"}]",
    "[{\"type\":\"function_call\",\"status\":\"completed\",\"call_id\":\"call_b\",\"name\":\"read\",\"arguments\":\"{\\\"chat\\\":\\\"C1\\\",\\\"at\\\":\\\"C1.1\\\",\\\"bytes\\\":4096,\\\"limit\\\":2}\"}]",
    "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"Amber (C1.1).\"}]}],\"usage\":{\"input_tokens\":34,\"output_tokens\":5}}"
  ]
}
JSON
python3 -B "$T" drive --case "$D/case.json" --bundle "$B" --sha256 "$H" --out "$D/trial"
~~~

The grant must match the question byte for byte. List 1–32 distinct reviewed chat keys. Each optional `ranges` entry gives inclusive, **one-based pair numbers**. Omitting a key in `ranges` selects that entire listed chat. Omitted chats stay outside the grant. Handles and message positions count within the approved slices. Here `C1.1` is the second user turn in the source. The question starts a new empty chat. Try `lookup:false` or add `"restriction":"disabled"` to a selected chat for denial controls. A rejected grant cannot silently become a smaller selection.

Use up to 100 synthetic chats, 1024 pairs total, 20,000 UTF-8 bytes per message. `reopen:true` reopens the queued workspace before claiming the reply. The single-use grant expires on restart. Expect stage `reselect` and zero model calls. `window` sets the synthetic profile to 8192, 16384, 32768 (default), 65536 or 131072. The production API budget still applies its cap. Check the actual `inputLimit` in `result.json`.

## Manual steps

Remove `scripts` and rerun with a new `--out "$D/live"`. Keep the process running. Inspect only the exact `00.request.json` body. Supply a complete Responses output array or full response body in a private UTF-8 file. Do not splice action text or add defaults. In a second shell with the same variables, submit one response.

~~~sh
DIGEST=$(shasum -a 256 "$D/live/00.request.json" | cut -d' ' -f1)
python3 -B "$T" respond --out "$D/live" --step 0 --request-sha256 "$DIGEST" \
  --response-file "$D/response.json" --input-tokens 0 --output-tokens 0
~~~

Repeat for each new numbered request, starting at step 0. An immediate assistant reply ends at step 0. Each step accepts one response up to 32,768 UTF-8 bytes. An output array receives a completed envelope with supplied usage (zero means unmeasured, scripted default 11/7). A full response keeps its own status, items and usage. `--text-file` accepts the same whole JSON documents.

The output directory must be new, under a private 0700 directory within `/private/tmp`. Only the numbered request bodies and `result.json` remain after normal exit. Do not share the directory. Inputs and handoff files are temporary. The report records the phase, dispatch and receipt counts, cumulative page and fragment counts in each frame, and the size and SHA-256 of the committed peer-visible answer. A completed harness may record a host rejection. Check `stage`, `stopped`, and each actual request before drawing conclusions.

## Dedicated grant and ordinary chat

In ordinary chat, choose the model in the lower-right corner on either paired client. The App Server checks access to each source and the selected recipient. For a paired-client tool replay, see [Agent tools](AgentTools.md).

This driver exercises the older dedicated browse protocol. The synthetic host client supplies a single-use local proof, the reviewed question, selected model route and exact chat intervals. The peer checks the committed answer. A changed selection requires a new review. This protocol rejects another device's proof, web or terminal grants and other attached sources. It cannot restore old permissions from a draft or fall back to ordinary discovery.

The API route uses OpenAI Responses with parallel calls disabled. One completed function call is paired with its returned data under the same call ID. Plain answers can finish at the first request. A catalog, filtered results, a matching position and a delivered message excerpt represent different evidence. The host lists delivered original byte spans. The model's own chat and position labels never create sources. The subscription route has separate text protocols. In the current chat only, its directory can contain previews. The directory alone is insufficient to cite original messages. Older hosts have no fallback route for these selections.

The v1 grant covers at most 32 chats and 1,024 complete exchanges in aggregate. A read page contains at most 16 messages and 20,000 UTF-8 bytes within its approved interval. A page can end inside a message. Use the returned cursor to continue. The literal search reports at most eight positions per page. The initial API request contains the question and function definitions. It carries no automatically selected chat messages. No directory is read until the model asks. The lookup and output budgets still apply.

## Broader scopes under evaluation

The four potential shortcuts are this chat, this Area, selected project, and the eligible workspace. The proposal is to resolve these locally at review time into a shrinkable list of exact intervals. Map no-Area chats separately. Every approved interval would retain its own host-verified identity, location, content and access revision. The list would exclude ineligible messages before cataloging, ranking or counting. New chats and new messages would require new approval. Changes to reviewed records would stop the attempt.

Larger authorizations require capability negotiation and bounded storage for the review snapshot. Keep page size, tool calls and reply space separate from authorization size. Index by message and run within each immutable state to avoid repeated full scans. Revalidate at each dispatch, result and commit. Test an approved 81st chat, duplicate titles, an unread suffix, a missing project, intervening edits, and revocation. A search hit or a final page of a filtered listing cannot establish complete coverage. This proposal does not change v1 behavior.

## Current-chat subscription replay

Run this separately from the multi-chat Responses replay. Use the same verified offline test bundle. A 16K or 32K synthetic source chat may contain up to 2,048 pairs. The owner explicitly approves one inclusive interval of up to 1,024 pairs. Positions start at 1 within that interval and keep their original numbering across pages. The first request has no automatic history.

```sh
root=$(mktemp -d /private/tmp/current-chat.XXXXXXXX)
python3 -B - "$root/case.json" <<'PY'
import json,sys
rows = [[f"Panel {i} review.", f"Draft {i}."] for i in range(1,221)]
rows[1] = ["Which paper for the signs?", "Try ivory."]
rows[217] = ["I chose ivory.", "Understood."]
rows[218] = ["Change the paper to grey.", "Noted."]
case = dict(ask="Which paper did I choose?", window=16384,
            grant=dict(version="synthetic-current-v13", approved=True, first=2, last=221),
            turns=[["Left boundary","Outside"]] + rows + [["Right boundary","Outside"]],
            scripts=['{"action":"browse","maxItems":128}',
                     '{"action":"browse","startAt":129,"maxItems":92}',
                     '{"action":"open","positions":[2,218,219]}',
                     '{"action":"answer"}', "Grey."])
with open(sys.argv[1], "x") as f:
    json.dump(case, f)
PY
python3 -B scripts/continuity-eval/dialogue_probe.py current --bundle "$B" --sha256 "$H" \
  --case "$root/case.json" --out "$root/out"
```

Use `{"action":"answer"}` at any point to keep the current originals and finish browsing, including after `all` or the last page. To select specific originals, use `{"action":"answer","positions":[2,218,219]}`. Every position must identify a distinct whole pair already opened within the grant, including any folded pair. A directory listing alone does not qualify.

In this example, positions 2, 218 and 219 correspond to source pairs 3, 219 and 220. Check that the final request contains the six originals, no directory and neither boundary. The supplied answer is scripted. The real host verifies the sources through paired readback. Use `approved:false` to check rejection before the first request. Omit scripts to hand back proposed text via `dialogue_probe.py respond` and the raw request digest. The new private output folder retains the synthetic case, requests, proposals and result for inspection. Never use real conversations or credentials.

For longer, continuous v13 selections, a requested directory fits previews from both speakers into the remaining planning budget. A shorter page can show longer openings. A tilde marks clipped text. Only the current directory page is shown. Distinct positions listed across pages can be opened together if they fit. Reads that cannot fit return a limit signal without silently shortening the originals. A new read of an opened pair rechecks both speakers. Repeated results, empty searches and invalid selections leave browsing available. Each model call still counts toward actual usage.

## Grouped API search

When the Responses menu offers `find_message_pages`, pass one literal substring and two or more distinct displayed handles. One example is `{"text":"revised","chats":["C1","C2","C4"]}`. Use `find_message` to search a single chat. The subscription text protocol also accepts grouped searches across reviewed chats.

Each selected chat consumes a page even without a hit. The receipt associates all pages with the same provider call ID. For each page, `searched` is the inclusive range inspected in the approved chat, `matches` lists up to eight positions, and only the first match supplies an excerpt. Use `next` or `next_pages` with the matching owner and step for further matches. Use `read` or `read_pages` for actual originals. Unread spans remain in `gaps`. Empty hits cover only the searched wording and interval.

Use a fresh call ID for each function proposal. A repeated search can produce a new receipt with `rechecked` set for unchanged pages. Each continuation still requires its own unspent signed cursor. The host checks every proposed page before reading. A rejected batch supplies no new evidence. The next frame identifies invalid requests or oversized pages so the model can choose another request or answer.
