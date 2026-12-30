# Reviewed chat browsing replay

This CPU DEBUG driver uses a temporary workspace, two test devices and the production one-turn chat selection, message route, queue, AgentRuntime and OpenAI Responses encoder. Earlier turns use fixed synthetic answers. The injected receiver returns only your supplied JSON. The wrapper runs the verified bundle under the package lock and a network-denying sandbox. Do not use personal data, real credentials or private reasoning.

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

Repeat per new request through step 3, subject to runtime limits. An immediate assistant reply ends at step 0. Each step accepts one response up to 32,768 UTF-8 bytes. An output array receives a completed envelope with supplied usage (zero means unmeasured, scripted default 11/7). A full response keeps its own status, items and usage. `--text-file` accepts the same whole JSON documents.

The output directory must be new, under a private 0700 directory within `/private/tmp`. Only the numbered request bodies and `result.json` remain after normal exit. Do not share the directory. Inputs and handoff files are temporary. The report records the phase, dispatch and receipt counts, cumulative page and fragment counts in each frame, and the size and SHA-256 of the committed peer-visible answer. A completed harness may record a host rejection. Check `stage`, `stopped`, and each actual request before drawing conclusions.

## Production conditions

In a normal task chat on the workspace host, choose a supported cloud recipient and the one-message chat browsing option. Add a chat and choose the first exchange. The last exchange initially matches the first. Extend the range if needed, preview the originals, return to the draft, then check the question, account, host, recipient and ranges before approving. Removing the selection leaves the draft. A change to any reviewed input requires another review. The host rejects combinations with web or terminal permissions, other attached sources, or a grant from a paired device.

The API route uses OpenAI Responses with parallel calls disabled. One completed function call is paired with its returned data under the same call ID. Plain answers can finish at the first request. A catalog, filtered results, a matching position and a delivered message excerpt represent different evidence. The host lists delivered original byte spans. The model's own chat and position labels never create sources. The subscription route has separate text protocols. In the current chat only, its directory can contain previews. The directory alone is insufficient to cite original messages. Older hosts have no fallback route for these selections.

The v1 limit is 32 chats and 1,024 complete exchanges in aggregate. The model has three navigation opportunities before its answer. Batch reads may consume up to six page operations in total. A read page contains at most 16 messages and 20,000 UTF-8 bytes within its approved interval. A page can end inside a message. Use the returned cursor to continue. The literal search still reports at most eight positions per page. The initial API request contains the question and function definitions. It carries no automatically selected chat messages. No directory is read until the model asks. The lookup and output budgets still apply.

## Broader scopes under evaluation

The four potential shortcuts are this chat, this Area, selected project, and the eligible workspace. The proposal is to resolve these locally at review time into a shrinkable list of exact intervals. Map no-Area chats separately. Every approved interval would retain its own host-verified identity, location, content and access revision. The list would exclude ineligible messages before cataloging, ranking or counting. New chats and new messages would require new approval. Changes to reviewed records would stop the attempt.

Larger authorizations require capability negotiation and bounded storage for the review snapshot. Keep page size, tool calls and reply space separate from authorization size. Index by message and run within each immutable state to avoid repeated full scans. Revalidate at each dispatch, result and commit. Test an approved 81st chat, duplicate titles, an unread suffix, a missing project, intervening edits, and revocation. A search hit or a final page of a filtered listing cannot establish complete coverage. This proposal does not change v1 behavior.

## Current-chat subscription replay

Run this separately from the multi-chat Responses replay. Use the same verified offline test bundle. The owner approves an inclusive interval in a synthetic conversation. The model sees eligible pairs numbered from 1 within that interval. A 16K or 32K fixture may contain up to 1,024 pairs. A current-chat subscription message is limited to 4,096 UTF-8 bytes. The first request has no automatic history. At most three lookup requests and one answer are available.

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
                     '{"action":"open","positions":[2,218,219]}', "Grey."])
with open(sys.argv[1], "x") as f:
    json.dump(case, f)
PY
python3 -B scripts/continuity-eval/dialogue_probe.py current --bundle "$bundle" --sha256 "$sha" \
  --case "$root/case.json" --out "$root/out"
```

Check that the final request contains the six originals, no directory and neither boundary. The supplied answer is scripted. The real host verifies the sources through paired readback. Use `approved:false` to check rejection before the first request. Omit scripts to hand back proposed text via `dialogue_probe.py respond` and the raw request digest. The new private output folder retains the synthetic case, requests, proposals and result for inspection. Never use real conversations or credentials.

For longer, continuous v13 selections, a requested directory fits previews from both speakers into the remaining planning budget. A shorter page can show longer openings. A tilde marks clipped text. Only the current directory page is shown, and previously listed numbers remain available for a combined open of up to 64 distinct pairs across pages. A directory does not establish the contents of a full message. The answer uses only opened originals. Reads that cannot fit return a limit signal without silently shortening the originals.

## Grouped API search

After a directory shows at least two approved chats and two page operations remain, the Responses menu offers `find_message_pages`. Its strict arguments are one literal substring and two or three distinct displayed handles. With three remaining pages, an example is `{"text":"revised","chats":["C1","C2","C4"]}`. Use `find_message` to search a single chat. The subscription text protocol keeps the single-chat action.

Each selected chat consumes a page even without a hit. The receipt associates all pages with the same provider call ID. For each page, `searched` is the inclusive range inspected in the approved chat, `matches` lists up to eight positions, and only the first match supplies an excerpt. Use `next` or `next_pages` with the matching owner and step for further matches. Use `read` or `read_pages` for actual originals. Unread spans remain in `gaps`. Empty hits cover only the searched wording and interval.
