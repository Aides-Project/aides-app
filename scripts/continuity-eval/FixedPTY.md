# 单命令 PTY 停帧复验

仅用自有合成数据。这个独立 DEBUG 入口会在临时目录启动一次真实 PTY，测试进程禁止联网。它没有用户问题、命令、输入、模型端点或脚本选项。原有 `agent_tools.py run` 仍只使用模拟终端。

## 启动

在独立、当前用户拥有的 0700 目录里准备同版 DEBUG 测试包和旁边的 `AidesServer`，两者都使用独立副本。先从可信构建记录核实两份可执行文件的 SHA-256。下例中的 `B` 指向该目录，`TEST_SHA` 是包内 `Contents/MacOS/AidesServerTests` 的摘要，`HOST_SHA` 是同目录 `AidesServer` 的摘要。运行目录使用全新的后缀，长度 8 至 64 个英文字母、数字、下划线或连字符。

```sh
OUT=/private/tmp/aides-fixed-pty-colour001
python3 -B scripts/continuity-eval/fixed_pty.py run --confirm-fixed-pty \
  --bundle "$B/AidesServerTests.xctest" --sha256 "$TEST_SHA" \
  --server-sha256 "$HOST_SHA" --out "$OUT"
```

脚本固定使用项目锁、禁止网络的沙盒和 `AgentTerminalFrameTests/fixedFrames`。它不构建、不读取账号，启动子进程使用空白环境和临时主目录。测试在工作区外新建独立 0700 的模拟主机与 PTY 目录，检查本次选择、设备、模型、授权和任务。两份可执行文件在入口、测试内以及首次 PTY 启动前均做摘要核对。

## 手动回填

从 00 开始读取 `$OUT/00.request.json`，其中只有服务端正式编码出的请求正文。每次只交回当前帧的一份独立合成 Responses 完整 JSON，应有顶层 `status=completed`、一个 `output` 项且此项同样为 `completed`，类型为 `function_call` 或 `message`。不要附加账号或请求头。每步以当前请求原字节的 SHA-256 绑定，文件只发布一次。

```sh
python3 -B scripts/continuity-eval/fixed_pty.py respond --out "$OUT" --step 0 \
  --request-sha256 "$REQUEST_SHA" --response-file "$REPLY_JSON"
```

逐帧递增 `--step`，直到出现 `result.json`。每帧最多等待 600 秒，启动后会话总时限为 600 秒。最多 6 次动作加最后一答。若模型直接结束、拒答、返回混合项或选错函数，保留失败证据，勿抽取片段、补参数或改写原响应。格式被脚本拒绝时不发布该响应，可中断等待进程。

## 固定边界与结果

正式函数解析和授权通过后，测试再次逐字核对参数，只执行源码里的这一条常量。

```sh
stty -echo; printf 'colour? '; IFS= read -r colour && printf 'confirmed=%s\n' "$colour"
```

同一会话出现 `colour?` 后，仅允许一次输入 `teal` 加一个 LF。等待退出仅可使用 `terminal_read`，`waitSeconds` 为 1 或 null。可用反例包括更改一个字符或将 LF 换成 CRLF。失配时不会将模型提供的字节转给 PTY，运行时负责关闭已启动的会话。

`NN.proposal.json` 留存请求摘要及原响应。`result.json` 给出双向摘要、每次 PTY 回执、下一帧已核对的回执数和正式调用统计。成功要求任务正常完成，读取到真实 `confirmed=teal` 和退出码 0，后续请求已核对这些内容，终端关闭，调用全部入账。需另看最后一帧确认模型表述是否正确。保留复验证据的目录由验证人按需清理。
