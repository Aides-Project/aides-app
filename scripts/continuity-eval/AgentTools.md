# Offline agent tool replay

This DEBUG receiver creates an empty temporary workspace, pairs two simulated clients and registers the execution host using a single-use desktop proof. It runs one turn through admission, claim, AgentRuntime, the dispatch ledger and reply commit. HTTP exchanges stop inside the injected receiver. No model, account, network or live shell is needed for `run`.

- For an ordinary chat, set both `web` and `terminal` to false. Use `"requester":"host"` (default) or `"requester":"peer"`. Either client can request actions on the same host. Each review uses a fresh proof from the requesting client's authenticated session. The receiver declines by default. Set `"event":"approve"` to accept each pending action in this synthetic trial.
- Setting either flag to true exercises a separate compatibility route. It requires a host-local submission proof and a one-message grant for the selected tools. It excludes ordinary workspace discovery. A peer cannot submit this grant.

Use only synthetic text. The output directory retains the question, raw request bodies, injected replies and task report. Keep it private. The subscription and API files contain the exact encoded HTTP body without headers. The local route uses the stub receiver and records a JSON view of `ModelContext.reviewableText()`. It does not measure MLX inference or its chat template.

## Scripted replay

From the matching isolated checkout, set `B` to the absolute path of a private `AidesServerTests.xctest` clone in an owned 0700 directory. Set `H` to the trusted SHA-256 for `Contents/MacOS/AidesServerTests` in that bundle. A rebuild from an isolated package root uses `/Users/yijiang/Desktop/aides/with-aides-lock swift test --disable-automatic-resolution --filter AgentToolReplayTests`. The script itself uses the prebuilt bundle with the same lock and a network-denying sandbox.

```sh
umask 077
D=$(mktemp -d /private/tmp/aides-tools.XXXXXX)
T=scripts/continuity-eval/agent_tools.py
cat > "$D/case.json" <<'JSON'
{
  "route": "subscription",
  "ask": "Find the palette and read its two colours.",
  "requester": "peer",
  "event": "approve",
  "web": false,
  "terminal": false,
  "scripts": [
    "{\"action\":\"search_web\",\"query\":\"palette\"}",
    "{\"action\":\"open_url\",\"url\":\"https://example.org/synthetic\",\"offset\":0}",
    "{\"action\":\"open_url\",\"url\":\"https://example.org/synthetic\",\"offset\":15}",
    "Indigo and ochre."
  ]
}
JSON
python3 -B "$T" run --case "$D/case.json" --bundle "$B" --sha256 "$H" --out "$D/search"
```

Choose `subscription`, `api` or `local`. Repeat the same case with `"requester":"host"` in a new output directory. Compare `requester`, `executor`, `reviews`, `actions`, `answer` and `peerAnswer`. The executor identifies the host in the tool offer. Only entries in `actions` reached a fixture. This is a two-client simulation in one process.

The fake web provider returns one search hit with only a snippet. Opening its exact URL at zero yields the first passage and the next UTF-8 byte offset. The second passage requires the same provider instance and offset 15. No other URL can return a page. Search and open never contact a site.

For the dedicated terminal route use the following input.

```json
{
  "route": "api",
  "ask": "Start the test session, check if it is ready, then enter blue.",
  "web": false,
  "terminal": true,
  "scripts": [
    "{\"action\":\"terminal_start\",\"command\":\"read colour\"}",
    "{\"action\":\"terminal_read\",\"session\":\"T1\",\"waitSeconds\":5}",
    "{\"action\":\"terminal_write\",\"session\":\"T1\",\"input\":\"blue\\n\"}",
    "Sent blue."
  ]
}
```

These proposals go only to an in-memory fixture. It reports `FAKE-READY`, `FAKE-WAITING`, then `FAKE-RECEIVED` with the input. A stop action with the same session reports `FAKE-STOPPED`. The fixture never evaluates command text. Supply a single plain-text reply to check a direct answer without tool use.

## Exact fake terminal checks

For a strict replay add `"expectedCommand":"read colour"` and `"expectedInput":"blue\n"` to the terminal case above, or pass either field once on the command line. For example, save the original terminal case as `"$D/terminal.json"` and run in zsh or bash.

```sh
python3 -B "$T" run --case "$D/terminal.json" --bundle "$B" --sha256 "$H" \
  --out "$D/checked" --expected-command 'read colour' --expected-input $'blue\n'
```

Each supplied expectation requires exactly one matching operation. Comparison uses the decoded UTF-8 bytes, including newlines, whitespace and Unicode composition. Each value must contain 1–3072 bytes without NUL. Enabling either check limits the fixture to one start and one write. Successful writes return only `FAKE-RECEIVED` and keep the fake session running until stop or the end of the turn. A second start or write reaching the fixture stops the trial, even with a new call ID. This works in scripted and paused sessions with `terminal:true`. It cannot select a real PTY or run with `pageWindow`.

The CLI exits nonzero for a mismatch. Check `terminalChecked` in `result.json` and the optional `terminalMismatch` code (`commandBytes`, `inputBytes`, `commandRepeated`, `inputRepeated`, `missingCommand` or `missingInput`). These diagnostics contain no argument values. The host can have completed a direct answer even when the expected operation was missing. Inspect the original task status separately. Use only synthetic examples. Case and proposal files retain their original values, and command-line arguments can appear in shell history.

## Native Responses calls

Inspect the top-level `tools` field in each captured cloud request. When present, the adapter converts a single complete scripted action object into a completed `function_call`. It uses the action value as the function name and serializes the remaining arguments. Only in the script adapter, a legacy terminal read without a wait maps to a null wait. For example, the first open needs an explicit `offset` of zero. IDs are `fc_000` and `call_000` for step zero, advancing with each frame. Only known web, terminal and result-reading actions use this conversion. Text, unrelated business JSON and concatenated messages remain assistant content. A body without `tools` keeps the legacy message format, including on subscriptions. The host checks the actual grants and current catalog.

Each simulated cloud frame also writes `NN.response.json` with its provider response before stream wrapping. For a replayable approved call, inspect the next request's `input` array. A `function_call` and its `function_call_output` must share the same `call_id`. Check `parallel_tool_calls` is true on the current host tool contract and false on legacy single-call contracts. Function schemas remain strict. Terminal input and stop actions are only available on live sessions.

The API route offers native functions for eligible ordinary turns and explicit tool grants. The subscription route uses its pre-existing single-text-message stream. Unexpected provider functions in a subscription tool turn fail closed. Non-tool turns have no function catalog. No request is retried in a different protocol.

On the API route, an operation requires a completed typed function call. Each proposed action still requires its own validation and any applicable approvals. An assistant message containing JSON is an answer. To test the distinction, pass a real message item in a response array with `responseScripts:true` or `--response-file`. A direct answer can finish the turn while tools are available. Approved pairs retain the call ID across the current turn. The host does not replay rejected arguments or terminal input as function arguments. It sends the receipt as marked data instead. Terminal output can itself include echoed input. A trusted host line identifies accepted writes by session alias and result number, without reproducing the input. Only program output or status can establish what the command did.

An opened HTTPS page reports `offset` and `endOffsetExclusive` in UTF-8 bytes of the extracted text. Follow its `nextOffset` on the returned URL while `endOfPage` is false. The end of a snapshot does not fill an earlier gap. Search snippets are separate from opened pages.

A terminal read accepts `waitSeconds`. The built-in v2 PTY also accepts it at launch, with or without a directory. Native calls supply all fields shown in their schema. Use null for the short default observation, zero for immediate return or a positive whole number of seconds to await output or exit. Text calls can omit the field.

Where offered, `waitForExit` defaults to false for interactive commands. Set it to true with a positive `waitSeconds` to wait through progress for exit or the deadline. For example, `{"action":"terminal_read","session":"T1","waitSeconds":45,"waitForExit":true}` is one observation. The PTY keeps draining into its bounded buffers. A timeout returns the current frame and leaves the process running in the same session. Read further pages there if truncated. Explicit fixture deadlines still apply.

## Permission and cancellation controls

In ordinary mode a direct answer on this empty chat costs one call. Try a search with no approval event and check for a declined review and zero provider actions. The separate message-only test checks that neither tool is offered. On a dedicated single-tool turn, try requesting the other capability. No provider action should run.

One optional `event` can be added to a synthetic case.

| Event | Intervention | Expected result |
| --- | --- | --- |
| `approve` | The simulated requester accepts each review on an ordinary or dedicated dual-tool turn | Each approved call can reach its fake provider |
| `deny` | The requester declines the first pending action | A decline ends all tool use, closes active sessions and permits only a final summary |
| `spentProof` | Reuse the proof consumed by host registration | No task or request |
| `peerProof` | Bind the proof to a different paired device | No task or request |
| `revokeFirst` | The peer revokes the host device while the first proposal is in flight | No action or later frame |
| `cancelSecond` | The requester cancels the task while its second proposal is in flight | The first action may have run. No second action or later frame |

On the dedicated dual-tool route, a search followed by a terminal start and a terminal write triggers two cross-tool decisions. Each requires its own host-issued ID and local proof. An ordinary turn also requires approval for the initial search. With `event:"deny"`, supply a direct reply after the declined action. Omitting the event also declines any pending action. A repeated function call after denial cannot execute or open a second review. Compare `reviews` with `actions` in the report. Each review records the action, the SHA-256 of the proposed value, any offset and the decision.

The in-flight controls use the real service methods. Compare `committedStatus` in the paired task ledger with `status` from the runner. The two proof controls apply to turns with a tool selection. The cancellation control needs two dispatched frames. The terminal example supplies both.

## Pause and respond

Omit the entire `scripts` field, start `run` with a fresh output directory such as `"$D/live"`, and leave the process running. From another shell, inspect `00.request.json` and hash those exact bytes. Keep the original request unchanged. The exchange waits for up to ten minutes, subject to the runtime's own deadlines.

```sh
REQUEST_HASH=$(shasum -a 256 "$D/live/00.request.json" | cut -d' ' -f1)
printf '%s' '{"action":"search_web","query":"palette"}' > "$D/proposal.txt"
python3 -B "$T" respond --out "$D/live" --step 0 --request-sha256 "$REQUEST_HASH" \
  --text-file "$D/proposal.txt" --input-tokens 20 --output-tokens 8
```

Use `--text-file` for the same convenience conversion as `scripts`. For an exact simulated provider reply, use `--response-file` instead. It accepts a complete Responses `output` array or a whole JSON response with `status` and `output`. Only synthetic public response data belongs here. Omit any credentials, HTTP headers and private reasoning. The strict input limit is 32,768 UTF-8 bytes per response. A refusal control cannot be combined with this option. The local route uses text only.

With a fresh paused API case and a request that offers `search_web`, the following supplies an explicit first call.

```sh
cat > "$D/response.json" <<'JSON'
[{"type":"function_call","id":"fc_trial","status":"completed","name":"search_web","arguments":"{\"query\":\"palette\"}","call_id":"call_trial"}]
JSON
python3 -B "$T" respond --out "$D/live" --step 0 --request-sha256 "$REQUEST_HASH" \
  --response-file "$D/response.json" --input-tokens 20 --output-tokens 8
```

An output array gets a completed response envelope and the supplied token counts. A whole response retains its own completion status and usage. Both preserve all items, order, IDs and argument strings. A native assistant message containing an action example stays text. To test mixed messages, unfinished calls, refusals or invalid arguments, inject those provider items intact. Never extract the first item or a JSON prefix. To replay the same format in batch, add `"responseScripts":true` and supply one array or body encoded as a JSON string for each entry in `scripts`.

Repeat for each new request. Steps start at zero. Each accepts one answer bound to its request digest. The replay has no cumulative frame count limit. The case file is limited to 256 KiB. Model capacity, authorization and runtime checks still apply. Default scripted usage is 11 input and 7 output tokens per frame. Hand-entered usage for text or arrays comes from the reviewer.

Ordinary turns offer extended PTY controls. To request them on the dedicated route, set both `"terminal":true` and `"terminalVersion":2`. Each wait is a single action. Observe `elapsedMilliseconds`, `newOutputBytes` and `running` on each read. The current offer omits `remainingSteps`. A running process has unknown input state. The CLI never executes submitted commands. Real PTY testing is confined to fixed Swift fixtures.

For v2 on a capable host, the model can start a command with a literal working directory, resize a live PTY, and read retained output independently of the sequential stream. The following inert case exercises all three. A new directory launch and a resize after web use each require a separate decision, as does sending new terminal input.

~~~json
{
  "route": "api",
  "ask": "Start the example in the requested directory, adjust its terminal, stop it and inspect the tail.",
  "web": false, "terminal": true, "terminalVersion": 2,
  "scripts": [
    "{\"action\":\"terminal_start_in\",\"command\":\"pwd\",\"directory\":\"/tmp/a b\",\"columns\":92,\"rows\":32}",
    "{\"action\":\"terminal_resize\",\"session\":\"T1\",\"columns\":118,\"rows\":40}",
    "{\"action\":\"terminal_stop\",\"session\":\"T1\"}",
    "{\"action\":\"terminal_scrollback\",\"session\":\"T1\",\"offset\":null}",
    "Stopped."
  ]
}
~~~

Only a session from this attempt can be named. Offsets are bytes of sanitized UTF-8. A null offset reads the tail. For sequential paging, start at zero or the returned firstOffset and continue at that session's nextOffset. At most the last 128 KiB is retained per session. A stale cursor fails without substituting a different page. An exited process may still have output, and an old completed session can be evicted as new ones start. Closing the turn clears all sessions. Restarting a task never resumes a process.

The independent [fixed PTY handoff](FixedPTY.md) verifies the two binaries and checks one fixed command and one literal input before using the actual PTY. To test the compiled workflow, the real directory, window and retained output controls, and the fixed negative cases in an isolated checkout, run

~~~sh
AIDES_AGENT_TOOL_PTY=fixed AIDES_ENABLE_MLX=0 GIT_ALLOW_PROTOCOL=file /Users/yijiang/Desktop/aides/with-aides-lock swift test --disable-automatic-resolution --no-parallel --filter 'AgentTerminalWorkflowTests|AgentTerminalControlTests|HostTerminalTests|AgentToolPolicyTests|AgentToolReplayTests'
~~~

The script verifies all captured request and proposal digests. A successful process can record an intentional rejection. In `result.json`, check `stage`, `status`, `rejection`, `tasks`, ordered provider calls and received counts. `actions` records calls reaching the provider fixtures, including denied or failed attempts. Verify actual passages in the following request and final `answer` and `peerAnswer` separately. The fake actions establish plumbing and authorization behavior only.

## Explicit integration controls

These Swift checks are independent of `run`, require separate opt-ins and use fixed simulated model responses. The terminal controls exercise both the native API and the subscription message route. None accepts a case file, model text, custom commands or a URL from the reviewer. Run from the matching isolated package root. The terminal helper requires the matching `AidesServer` executable alongside the build's test bundle.

The **terminal control** starts a real session in a fresh temporary directory. Only a fixed shell string using `printf` and `read` is accepted. The input is fixed to `teal` and a newline. The test checks for the returned marker in the next model requests and stops the session.

```sh
AIDES_AGENT_TOOL_PTY=fixed /Users/yijiang/Desktop/aides/with-aides-lock swift test --disable-automatic-resolution --filter AgentToolReplayTests/fixedTerminal
```

The bounded wait and revocation checks use fixed temporary sessions running only sleep and printf. They check one start, one read, and no subsequent frame after cancellation or loss of the host grant.

~~~sh
AIDES_AGENT_TOOL_PTY=fixed /Users/yijiang/Desktop/aides/with-aides-lock swift test --disable-automatic-resolution --no-parallel --filter AgentToolReplayTests/fixedQuietCommandAndInFlightRevocation
~~~

The **public page control** makes a real HTTPS request. Run only when access to [example.org](https://example.org/) has been authorized. It permits one initial `open_url` on that fixed URL, no search, no further pages and no terminal. It checks that the example text reaches the simulated receiver and that the final reply includes the source.

```sh
AIDES_AGENT_TOOL_PUBLIC=example.org /Users/yijiang/Desktop/aides/with-aides-lock swift test --disable-automatic-resolution --filter AgentToolReplayTests/fixedPublicExample
```

## Receipt and context checks

For a desktop check, use either paired device and select the chat model in the lower-right corner. The model can answer directly or propose a public search, a URL, or an interactive terminal action. Check the receiving model, execution host and account. Review the exact outbound terms or URL, command, working directory, input or window change before allowing that step. Declining ends further tool use for this reply. A shell command can access the host account's files and network. Stopping closes owned sessions. It cannot reverse prior effects or guarantee termination of detached processes.

The host opens public HTTPS pages only, using anonymous requests. Mwmbl receives search terms. Search hits are snippets. A page receipt uses UTF-8 offsets into the extracted text. Search coverage varies by language. Further requests consume the chosen model's allowance. Service terms and deployment-specific quotas still need review before distribution.

For an offline long-result trial, add `"pageWindow":16384` or `"pageWindow":32768` to a subscription case. The synthetic page at `https://example.org/synthetic` then has six 6144-byte parts. At step zero open offset 0. Continue with the returned offsets through 24576. The 16K trial can use its sixth step to request `{"action":"read_result","step":1}` if the first receipt shows an `omittedUTF8` gap. The 32K trial can open the remaining page at 30720. Then answer. The optional long terminal fixture returns a synthetic text ending in EPILOGUE and exit code 37 for each start. It never executes commands.

When the result context fills, `text` and `tail` are excerpts. The missing interval starts at the first number in `omittedUTF8` and stops before the second. Positions count UTF-8 bytes in the page or the sanitized terminal output frame. `read_result` consumes a step and reads one previously marked gap in this attempt's memory. The same gap can be read again. For linksRemaining, request read_result with the number of the receipt showing the remaining links. This does not repeat a network request or shell operation. For open_url, offset 0 fetches a fresh page and issued positive offsets use the current cache for that URL. Every new receipt must still fit together with the original question, earlier evidence and response allowance. A remaining gap is not evidence of absence.

For refusal controls, set `event` to `refusal` or `mixedRefusal` on a cloud route and give one syntactically valid proposal. The provider simulator returns it as a typed refusal or pairs the text with a refusal. Expect one request and zero tool operations. For direct JSON, the response `{"action":"summarize","version":"1.2"}` is an ordinary answer. No second call should be issued.
