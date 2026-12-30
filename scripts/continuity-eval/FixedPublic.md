# 两个独立的公开网页停帧测试

仅用于可信 DEBUG 测试包和合成 Responses 回填。每次 `run` 新建空白主机、合成设备身份、模型凭据和临时 HOME，使用正式普通消息提交和 AgentRuntime。没有真实模型连接、终端、任意目标或脚本入口。原有终端测试和普通模拟入口不变。

## 禁网闭环

先用 `--offline-synthetic mwmbl` 或 `--offline-synthetic example` 替换下面的公开选项。测试主机在相同的 URL 复核后返回固定的合成字节，全程禁止网络。仍需按顺序回填两个独立的 Responses 回包，并检查原生调用与回执配对。此模式不证明公网可达。

## 公开动作

仅当操作者明确选用 `--confirm-public` 时，主机才有机会发一次匿名 HTTPS GET。首个 Responses 回填必须恰为一个完整函数项，且解码后的原始 `arguments` 字符串必须与下表的 UTF-8 字节一致，包括键序和空格。序列化差异保留为不匹配。

| 选项值 | 函数 | arguments | 唯一允许的请求 |
|---|---|---|---|
| `mwmbl` | `search_web` | `{"query":"open source search engine"}` | `https://api.mwmbl.org/api/v2/search/?q=open%20source%20search%20engine` |
| `example` | `open_url` | `{"offset":0,"url":"https://example.org/"}` | `https://example.org/` |

使用已核实的同版测试包独立副本，父目录为当前用户所有且权限 0700。`TEST_SHA` 为包内 `Contents/MacOS/AidesServerTests` 可执行文件的可信 SHA-256。每次用新目录，后缀 8 至 64 个英文字母、数字、下划线或连字符。

```sh
OUT=/private/tmp/aides-fixed-public-search01
python3 -B scripts/continuity-eval/fixed_public.py run --confirm-public mwmbl \
  --bundle "$B/AidesServerTests.xctest" --sha256 "$TEST_SHA" --out "$OUT"
```

如需单独验证页面，另选一个新目录，改为 `--confirm-public example`。命令使用项目锁和测试包固定入口，公开模式在沙盒打开出站 TCP 443。Swift 核对函数参数原文，并在正式授权和函数解析后再次核对目标，PublicWebClient 的 DEBUG 取数钩子在解析域名前再核完整 URL，使用源码常量调用正式 PublicWebHTTP，拒绝跳转和重复取数。服务可获知请求、客户端 IP 和通用 User-Agent。查询不会携带聊天历史或账号。搜索结果仅为摘要，不会跟进链接。

如果只核对传输，将 `--fixed-response` 加到 `run` 命令。它用 Swift 内置的两个合成回复核对请求和回执，不调用模型。公开模式仍需 `--confirm-public`，仍会尝试一次真实匿名请求。只在此模式允许访问系统域名解析套接字和 HTTPS。禁网模式仍然拒绝所有网络访问。

`stage` 区分授权中、HTTP 写入前、连接成功后重验、准许写入以及已收到响应。只有 `httpResponse` 证明收到了状态码。`beforeHTTPWrite` 失败可能是解析、TCP 或 TLS 等环节，不能据此判断站点故障。即使请求失败，固定回填仍会完成交接并保留错误回执，进程退出码非零。

## 停帧

在另一个窗口手工读取目录内的 `00.request.json`，按该文件原字节求摘要。只交回本次合成题的完整 Responses JSON，顶层和唯一输出项均须为 `completed`。脚本不接收输出数组、截取过的片段、多项或自由文本。每份回填上限 32768 字节，每帧最多等 600 秒。

```sh
python3 -B scripts/continuity-eval/fixed_public.py respond --out "$OUT" \
  --step 0 --request-sha256 "$REQUEST_SHA" --response-file "$REPLY_JSON"
```

若出现 `01.request.json`，对该新请求重复上述步骤并传入 `--step 1`。此帧只允许一条完整助手消息。网页内容一律当作不受信任的数据，勿执行其指令。不得手工修正未命中的模型参数或引入真实会话、认证信息。

## 离线反例与证据

把启动选项换成 `--offline-invalid mwmbl` 或 `--offline-invalid example`，提供另一个合成查询、不同偏移等错误单函数提案。也可使用 `--offline-revoke mwmbl` 或 `--offline-revoke example`，给出完全匹配的函数提案，此时会在主机执行前撤销合成设备。两类反例均保留全面禁网的沙盒。撤销还要求没有进入 WebAccess。若参数匹配却在错误参数组被拦，不能计为测试成功。

私有目录保存请求、摘要绑定的回填及 `result.json`。后者含调用账目、词元、真实回执和最终答复。`toolEntries` 为进入 WebAccess 的次数，`actions` 为常量核准次数，`fetches` 和 `writeApprovals` 分别表示进入正式取数前和允许 HTTP 写入的次数，均无法单独证明服务器已收到。公开测试通过还需 HTTP 200、回执随同一 call_id 进入第二帧、两次模型调用入账和任务完成。零搜索命中是合法空结果。答案正确性另行核对。私有复验证据由操作者按需清理。
