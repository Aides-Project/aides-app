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
