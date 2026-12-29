# 普通聊天子任务的离线逐帧复验

只用虚构问题和经批准的测试材料。脚本创建一次性主机，在普通聊天里提交一条消息，经真实的授权、调度前的任务认领、AgentRuntime 和所选路线的请求编码，再由内存接收器逐帧停住。模型目录和凭证都是合成的，默认订阅型号为 `gpt-example`。可用 `--api` 单独复验 OpenAI Responses API 路线。本机不登录、不监听、不向外发送内容。普通聊天的 `run` 命令从本地仓库导出固定版本的 Tasks 与 Notes，用临时签名目录安装到一次性主机。两处均只提供 `list`，该次消息可用的来源由 `--grants` 决定。

## 准备

在本次独占工作树的包根运行。需 macOS、Xcode、可运行 `.mts` 的 Node、工作区本地 components、comp-tasks 和 comp-notes 仓库。先核验本版本 CPU DEBUG 测试包及可执行文件的 SHA-256。已有私有副本时直接使用其绝对路径和已核验的摘要。若从本次源码准备，下面的命令使用工作区的锁保护工具和 native 构建。只复制自己的测试文件。

~~~sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer AIDES_ENABLE_MLX=0 AIDES_ENABLE_SPARKLE=0 GIT_ALLOW_PROTOCOL=file GIT_NO_LAZY_FETCH=1 GIT_TERMINAL_PROMPT=0 /Users/yijiang/Desktop/aides/with-aides-lock python3 -B -c 'import sys,os; sys.path.insert(0,"scripts/continuity-eval"); import flagship; os.execv(sys.executable, flagship.CPU+sys.argv[1:])' build --build-tests --skip-update --build-system native -j 4
D=$(mktemp -d /private/tmp/aides-checks.XXXXXXXX)
B="$D/AidesServerTests.xctest"
mkdir -p "$B/Contents/MacOS"
cp -c .build/debug/AidesPackageTests.xctest/Contents/MacOS/AidesPackageTests "$B/Contents/MacOS/AidesServerTests"
H=$(shasum -a 256 "$B/Contents/MacOS/AidesServerTests" | cut -d ' ' -f 1)
python3 -B scripts/continuity-eval/test_subagents.py
~~~

以下命令会自行使用同一把锁。不要再套一次。测试包和组件镜像均在禁止联网的进程里运行。

~~~sh
F=scripts/continuity-eval/subagents.py
python3 -B "$F" run --bundle "$B" --sha256 "$H" --team --shared \
  --question '请核对 Workshop 里的 Tasks 和 Notes，分别查明各自有哪些标题。再列出两边同名的条目和各自独有的条目，并标出依据。'
~~~

- `--grants both` 为默认值，还可选择 `tasks`、`notes`、`none`。两处都安装，只有勾选的连接器有本轮授权。`none` 适合直接在问题中附上两份合成材料，或用简单问题观察是否直答。
- `--solo` 保留同一问题和来源授权，省略本轮的云端子任务授权。可用作单模型对照。
- `--show-bodies` 会在每个 `STEP` 后输出一行 `BODY`。默认只显示路径和最后的回执，回执含合成主答。本工具不会代发任何请求。不要传入密钥、请求头或真实用户资料。
- `--timeout` 为每帧的实际等待秒数，默认 300，允许 1 至 600。问题上限为 4096 个 UTF-8 字节。

## 明确区分共享、逐段授权和旧版对照

| 命令 | 合成人类在本轮作出的选择 |
|---|---|
| `run --solo` | 单独作答，仍可按原有授权检索。与分工对照时保留同一 `--grants` |
| `run --team --shared` | 明确同意每位助手都可看到本条完整的合成问题。可见来源仍由 `--grants` 和正式主机决定，核对 `SUMMARY.sharedInput=true`。两份明确的内嵌原文仍须逐段选择 |
| `run --team --grants none --choices …`、`home --subagents --choices …` | 按段逐一指定接收方。可加 `--separate` |
| `run --team`、`home --subagents` | 未指明共享范围，向正式准入流程提交旧格式，预期主机拒绝且没有 `STEP`。普通聊天不加 `--team`、`--solo` 或 `--no-lookup` 的旧命令也属于此类 |
| `run --team --legacy-replay`、`home --subagents --legacy-replay` | 仅在本次隔离的合成任务内重放旧版行为，核对 `legacyReplay=true`。此类结果必须与正式准入结果分开统计 |

只有整题确实适合所有助手时才能用 `--shared`。不要用它测试含私有段落的草稿。协议版本、模型决定、工具授权和勾选分工都不能代替人对发送范围的选择。`--shared` 仅用于普通聊天。`--legacy-replay` 仅供测试旧实现，不确认任何新的真实权限。两者互斥，均不能与 `--choices`、`--separate`、`--solo` 或 `--no-lookup` 组合。主机拒绝不会触发自动重试。

未按段划分的团队请求使用独立的 `team-input.txt`，旧包无法读取普通问题文件来提交这些内容。脚本在首次显示请求前核对主机的 `mode.json`。只有显式选择旧版对照才在对应测试任务中开启临时兼容开关。未确认的请求使用 `reviewRequired=true`，若仍出现模型请求则立即停止验收。

## 按段选择两份原文的比较范围

用下列合成问题验证整题共享仍受主机的双原文限制。预期退出码为 2，只有 `DIAGNOSTIC`，其中 `kind=scopedInputRequired`、`sharedInput=true`、`dispatched=0`。若继续复验，保留两份原文，另行指定每一段的接收方。脚本不会自动重试或为你选择范围。

~~~sh
python3 -B "$F" run --bundle "$B" --sha256 "$H" --team --shared --grants none \
  --question 'Compare.
Quote A: Lark31 costs 870.
Quote B: Finch62 costs 910.'
~~~

普通聊天用 `run --team --grants none --choices`，Home 用 `home --subagents --choices`。两者都只允许只读判断。保留每段文字、原始顺序、标题、数字和出处。仅使用合成数据，草稿仍会出现在本机命令参数中。

| 选择 | 可见范围 |
|---|---|
| `firstAndMain` | 第一份原文的检查者和主答 |
| `secondAndMain` | 第二份原文的检查者和主答 |
| `checksAndMain` | 两位检查者和主答 |
| `main` | 仅主答 |
| `withheld` | 仅本机草稿，不得出现在任何模型请求 |

`--choices` 接受逗号分隔的列表或 JSON 数组。按应用划出的条件顺序逐个指定，最多 48 段。换行或句末标点可以分段，引号中的内容和小数点保持完整。条件为空时也要明确提供 `--choices '[]'`。普通聊天把条件写在两份有明确标题的原文之前。两份原文本身按出现顺序固定分给 I1、I2，Home 的两份签名原文按 `--first`、`--second` 固定分给 S1、S2。不要把私有条件追加在第二份原文末尾，该位置仍属于原文。两组均只由主答读齐两份原文。

~~~sh
F=scripts/continuity-eval/subagents.py
Q='Check the Orchid41 discount.
Check the Sycamore82 surcharge.
Use a shared budget of 950 credits.
Give the comparison in one short sentence.
Keep Sequoia94 as an unsent draft.'
A='Quote A: Lark31 costs 870 credits.'
C='Quote B: Finch62 costs 910 credits.'
P='firstAndMain,secondAndMain,checksAndMain,main,withheld'
python3 -B "$F" home --bundle "$B" --sha256 "$H" --show-bodies \
  --subagents --choices "$P" --question "$Q" --first "$A" --second "$C"
python3 -B "$F" run --bundle "$B" --sha256 "$H" --show-bodies \
  --team --grants none --choices "$P" --question "$Q
$A
$C"
~~~

两条命令均支持 `--realtime`。普通聊天可加 `--api`，Home 保留 `--withdraw` 和 `refuse`。分段草稿上限 32768 个 UTF-8 字节，最终获准消息仍须符合主机的容量限制。新版走专门的草稿文件，旧测试包无法当作普通问题提交。

核对 `SUMMARY.scoped=true` 和 `comparisonSteps`。Home 另核对 `subagents.version=2`。默认规划只见比较类型和编号，普通聊天协调帧只增加每项编号、来源和状态。每位助手只见对应原文和获准的条件。主答可使用其余所有获准条件。核对每项真实 `BODY`，逐帧原样回填。脚本按草稿原始字节复核角色、条件与原文范围，再显示对应的 `STEP`，不按抵达先后决定材料编号。

### 明确要求两项独立检查

在上面任一条分段命令追加 `--separate`，保留相同的 `--choices` 和原始问题。主机会直接发起两项检查，省去规划请求。普通聊天仍可在收到部分结果后协调。脚本要求应用先检查完整草稿的本机处理限制，把相关条件设为 `withheld` 无法跳过检查。缺少明确分段选择、测试包不支持该模式或出现规划帧时，脚本不会自动退回默认路径。

核对 `SUMMARY.separate=true`，确认 `comparisonSteps` 不含 `planner`。此时按段投递的版本为 3，Home 的子任务授权仍为版本 2。普通聊天通常收到 I1、I2、可选的 `coordinator` 和 `answer`。Home 正常比较为 S1、S2 和 `answer` 共三帧，撤权对照在两项检查同时在途时停止，共两帧。两项可逆序到达和回填，实际重叠仍按开始、结束时间验算。

## Home 两份原文的订阅对照

`home` 单独使用已核验的 CPU 测试包和合成 ChatGPT 订阅，无需组件镜像、Node 或 API 密钥。`home-research.py` 的原有复验方式保留。用 `--first`、`--second` 传入两份不同的合成消息，分别对应 S1 和 S2。省略它们时沿用两份六月交货的默认报价。问题和每份原文各限 4096 个非空白 UTF-8 字节，首尾不留空白。

~~~sh
F=scripts/continuity-eval/subagents.py
Q='Which supplier can deliver before the June 8 opening? Identify what is missing.'
A='Quote A: delivery June 6, installation time not confirmed.'
C='Quote B: delivery June 9, setup included.'
python3 -B "$F" home --bundle "$B" --sha256 "$H" --question "$Q" --first "$A" --second "$C"
python3 -B "$F" home --bundle "$B" --sha256 "$H" --question "$Q" --first "$A" --second "$C" \
  --subagents --choices checksAndMain,checksAndMain
~~~

脚本先在一次性主机上分别完成两次普通消息提交，再用原始消息标识查找对应的真实签名来源，按 S1、S2 顺序核对原文和接收方后确认。两次准备消息的账本另记在 `setupCalls`。两条命令都可加 `--show-bodies`、`--timeout` 和 `--realtime`。默认暂停检索时钟。勾选仅表示允许，独做与分工由收到问题的主模型决定。按每帧真实请求在另一个终端使用下节的 `answer` 或 `fail` 原样回填。独立验收不要给判断者附带示例答案。

| 路径 | 实际提交的上下文 | 正常派发次数 |
|---|---|---|
| 未勾选 | 直接比较问题和两份原文 | 1 |
| 已勾选，规划选择独做 | 规划只见比较类型和原文编号，再交两份原文和获准条件比较 | 2 |
| 已勾选，规划选择分工 | 规划、分别只收一份原文的两项检查、基于两份原文和检查结果的汇总 | 4 |
| 已勾选、按段选择且加 `--separate` | 两项检查和汇总 | 3 |

- `SUMMARY.comparisonSteps` 按帧目录名标明 `planner`、`S1`、`S2` 或 `answer`，顺序以 `frames` 为准。脚本在显示每个 `STEP` 前校验对应问题和原文。两项检查可以同时挂起，允许后到先回。用时间戳核对实际重叠。
- `requestsSent` 核对该比较任务的已派发调用和实际截获帧，排除准备消息。重新打开同一主机后，还会核对任务、派发计数和可见结果。勾选时 `subagents` 记录本次许可，`visibleRequestsSent` 来自仍可查看的 Home 回执。未勾选时旧版 Home 回执未提供后两个字段。
- `SUMMARY.comparisonRecord` 原样保留重开后主机详情中的分工记录。`direct` 表示未授权分工，`solo` 表示已授权且规划选择独做。`firstOnly`、`secondOnly`、`both`、`noneReturned` 分别表示汇总时仅有 S1、仅有 S2、两份或零份经主机核实的报告。S1、S2 按原文顺序编号。核实范围包括回执与原文引文，结论仍需独立验算。旧包可能没有此字段，缺失时不根据帧数、模型自述或传输成功推断。撤权隐藏详情后也没有此字段。
- 在勾选时另加 `--withdraw S1` 或 `--withdraw S2` 可测试撤权。仅在两项检查同时派发后，由另一台合成设备停用指定原文所属聊天的自动上下文权限。测试会在撤权完成前暂缓接收两份答复。撤权后不能看到答案或再次派发汇总，原来的派发保留在计数中。主模型选择独做或提前停止时，未触发撤权的回合不能算作撤权通过。
- 用 `python3 -B "$F" refuse "$STEP"` 模拟订阅提供方的结构化拒绝，帧状态为 `refused`。这与模型返回一段文字、`fail` 模拟传输故障、主机主动取消分别记录。`home` 不支持 `--api` 或 `answer --raw`。

## 真实时钟和关闭检索的对照

- `--realtime` 让主机使用正常检索时钟，人工判断和回填也消耗规划及协作时间。默认人工模式在等待时暂停注入的检索时钟。两种模式下 `--timeout` 都单独限制每帧的回填等待时间。即使给它设了 300 秒，真实时钟下的子任务仍可能先被主机取消。
- `--no-lookup` 同时省去普通检索和额外子任务授权。未指定 `--grants` 时自动使用 `none`，显式指定其他值会在启动前拒绝。`--grants none` 只控制组件授权，仍可配合明确的本条共享或逐段选择来复验分工。`--solo` 保留实际传入的值，关闭检索不会自动把它改成真。
- 两个开关可独立使用或叠加，也都能配合 `--api`。主机在第一帧前写入 `mode.json`，脚本核对 `realtime` 和 `noLookup` 两个布尔值，再与最终 `SUMMARY` 对照。旧包缺少标记时仅支持默认设置。

~~~sh
python3 -B "$F" run --bundle "$B" --sha256 "$H" --no-lookup \
  --question 'What is 13 times 7?'
python3 -B "$F" run --bundle "$B" --sha256 "$H" --realtime --grants both --team --shared \
  --question 'Which titles are common to Tasks and Notes?'
~~~

## 验证 API 请求正文

在上面的 `run` 命令加 `--api`，独做对照把 `--team --shared` 换成 `--solo`。保留相同的合成问题、来源授权和测试包。省略 `--api` 时走原订阅夹具。两路都使用隔离环境和合成凭证，均禁止联网。旧版仅订阅的测试包不能代替 API 测试包。

~~~sh
python3 -B "$F" run --api --bundle "$B" --sha256 "$H" --show-bodies --team --shared \
  --grants both --question 'List the titles in Tasks and Notes. For each list use pages of two. Which titles are in both lists, and which are unique to each?'
~~~

`--api` 调用生产的 `generateOpenAI` 编码流程，在 HTTP 发送前截取 `POST /v1/responses` 的请求正文。每个 `STEP/request.json` 原样保留 `model=gpt-6.3-astra`、`store=false`、`input`、`instructions` 和本次请求的 `max_output_tokens`。脚本不补推理级别或改写角色，不把订阅请求改造成 API 请求。原始字节以文件为准，`BODY` 的前缀和行尾换行属于终端显示。

API 帧可按下节使用普通文本，也可将完整的 Responses JSON 正文从标准输入交回。每个帧仅择一种。原始回填限 2 MiB，与生产响应上限相同。不要附带 HTTP 头、SSE、日志、外层封装或密钥。

~~~sh
python3 -B scripts/continuity-eval/subagents.py answer "$STEP" --raw < response-body.json
~~~

- `--raw` 保留收到的 UTF-8 字节和摘要，经生产解码器处理。检查 `SUMMARY.route=openai` 和对应帧的 `responseFormat=json`。传输成功的 `status=ok` 只说明该帧交付了响应。另看 `providerStatus=completed` 或 `providerStatus=incomplete` 与 `incompleteReason=max_output_tokens`，后者说明达到输出上限。最终父任务状态要另查顶层 `status`。
- 帧中的 `inputTokens`、`outputTokens`、`reasoningTokens` 按原始回包的 `usage` 逐项核对，推理计数来自 `output_tokens_details.reasoning_tokens`。整个 `usage` 可以缺省。若提供用量，须同时含输入和输出计数，推理计数可选。计数须为 0 到 2147483647 的整数，缺失值不能视作零。实际回包与模拟文本要分开统计，夹具不会验证回包来自哪个服务。
- `--timeout` 覆盖每帧等待人工回填的真实时间。默认人工模式仅暂停注入的检索时钟，重叠等待只扣除一次。`--realtime` 保留这段耗时。此计时不能验证真实 HTTP 请求的超时、取消时点、用量上限或账单。回包中的停止原因和用量不受暂停影响。

## 观察普通聊天行为

- 云端先允许普通检索，再单独开启「仅本条允许按需分配只读子任务」。模型、连接、凭证和所选来源在提交时固定。改选来源后需要重新开启。旧主机不可开启。不开启时仍可普通检索。普通本机聊天可直接由本机模型判断，始终留在本机。
- 主模型可直接回答，按正常检索步骤处理，或提交 1 至 3 项独立检查。没有独立工作、用户要求独做或需要用户澄清时，适合直接处理。主机复核整组选择器，依据现有条件检查来源、版本、字段、页数与总量。三次普通规划之外，子任务和协调合计最多额外六次模型调用。每项至多两轮。补读与补问共用第二轮。90 秒协作时间内每次模型请求最多等待 35 秒，工具还受原检索限额约束。
- 普通问题可用本条消息，能分辨多份材料时显示 I1、I2 等本条编号。另一种选择是 D1、D2 等已选获准文档，或某个实际列出的只读列表。助手只收到本项所需的投影。只有主机核证存有下一页且原问题允许时才提供一次继续读取的选择，助手不能指定其他句柄或范围。
- 同一问题内有多份带明确边界的材料，主模型可以按菜单选择 `{"source":"I1","focus":"requirements"}`，让主机附上固定的共同要求核对说明。该选择不能带自拟目标、工具或其他数据。不同核查目的仍可用经隔离检查的短目标。两者都只能使用本项原文和共同问题。
- 仅需存在性时验证 `matched`，只要某字段时检查真实回传的字段。单表字段证明由主机把已核实的精确查询与留在最终请求的引用编号关联。回传一行不代表只有一个匹配，完整结果与匹配数均核实后才可作此判断。跨表仅需标题时，检查每张表的总量、偏移量和下一页，不应看到其他列。
- 首份报告到达后，主模型可以等待收齐并直接汇总、要求收齐后再次复核、停止指定项或提前结束、向已完成的助手补问。没有空余额度时直接合成。引用必须逐字出现在所选原件中，主模型负责核实推论。中断后只使用恢复出的原件，不重发先前的助手请求。子任务的回答不能充当外部操作完成的回执。
- 子任务和主回复属于同一条聊天。展开查看主机的状态、材料类型、轮次和时长。单项停止和停止整条回复分别生效。历史记录只读。主机不把模型的原始回答、材料或自由文本目标写入跨设备进度。

### 核对同条消息内的材料归属

先把数量、预算和交期放在两份报价前，分别标注报价甲、报价乙。在一份报价内部另起一行写入不同的内部估价。交换报价顺序，比较每个请求的 `sourceOrdinal` 和完整正文。共同前言应在两边保留，内部估价与缩进应随所属报价移动。协调时再尝试把该金额放入给另一项的补问。核对该补问未发出，主回复仍能看到两份原文。

主机不会把末尾某句长得像用户条件的文字自动分享给两个助手。明确标给双方且独立成行的要求仅在能识别完整报价结构时才会分享。如果两份报价后都有备注，行数一致也无法证明备注到哪里结束。遇到这种歧义，主模型应说明没有独立核对，并建议把共同条件放在材料前面。仅出现在某个修订版内的要求随该版本发出，主模型负责核对其他版本实际满足哪些条件。请区分独立算出每份报价与独立核对全部条件。

## 按帧回答

运行进程需保持开启。每行 `STEP` 给出一个私有目录，包含未经重编码的 HTTP JSON 正文 `request.json` 和分开保存的配对端进度 `progress.json`。正文不含 HTTP 头。进行独立判断时只把本帧正文交给该帧的判断者，不要附带进度、其他请求或测试预期。请遵守该帧内的指令和真实句柄。若主模型直接作答，不要人为增加步骤。

在同一工作树的另一终端，将 `STEP` 设为目标目录的原始绝对路径。以下两种操作任选其一。

~~~sh
python3 -B scripts/continuity-eval/subagents.py answer "$STEP" < synthetic-output.txt
python3 -B scripts/continuity-eval/subagents.py fail "$STEP"
~~~

`answer` 从标准输入读到 EOF，接受 1 至 65536 个非空白 UTF-8 字节，拒绝 NUL。输入只包含当前帧应返回的可见文本，不附加外层传输封装或推理。脚本保留换行、空格及原始标点，不补全 JSON、不修正句柄。主机仍按每类输出自己的长度和格式限制处理。`fail` 模拟该帧的传输不可用。每帧仅接受一次提交。并行出现两个目录时，可先回答后出现的那个。主机可能在其他帧仍未返回时发出下一帧，也可能取消一帧。`finished.txt` 出现后该帧即关闭。

## 核验和边界

- `SUMMARY` 核对每个请求和已读答复的摘要、私有文件权限、派发次数以及原始数据没有被修改。`status` 和 `answer` 来自同一父任务和该聊天的配对端。正常退出仅表明传输和回执校验通过，仍需检查答案、引用、缺口和失败说明。
- `frames` 的 `startNS` 和 `finishNS` 是同一主机上的单调时钟读数。两个对应子请求的较晚开始时间早于较早结束时间，才证明它们在模拟传输内重叠。`peakInFlight` 是全部帧的峰值，可能包含协调请求。目录序号是到达顺序，不能直接当作子任务编号或调度顺序。配对端 `events` 记录主任务及各子任务的真实状态，`calls` 是主机已派发的调用账本，`receipts` 是主机当前可见的组件回执。某项材料实际传给哪一帧，须按该帧正文核对。
- 若主机撤销等待，帧可能显示 `cancelled`。停止原因和是否采纳由主任务及各项 `events` 决定。此时不要继续提交该帧，其他仍开放的帧可以继续。回填命令输出的摘要只证明文件已发布，是否交接成功要检查最终帧状态。只有主机读到答复的帧才提供对应的响应摘要和服务状态。不能根据 `ok` 或服务正常停止推断父任务已采用该结果。
- 即使暂停检索时钟，其他有效期仍照常检查。纯文本答复的模拟用量、等待时长和重叠不能证明真实提供商的延迟、并发额度、账单或模型表现。
- 正常结束或 Ctrl-C 后删除本次临时会话。核对没有任务仍在使用测试副本后清理自己的副本。不要删除共享缓存、其他工作树、独立验收仍需使用的测试副本或证据。

## 没有正常回执时

`DIAGNOSTIC` 表示这次未取得完整的传输回执，退出码为 2。它只给出固定类别、计数和可核对的运行选项，不回显错误原文、用户提问、设备或来源标识。接收程序不自动关掉授权重试。复验时把这些结果单列。

| 类别 | 含义 |
|---|---|
| `binaryInvalid`、`mirrorFailed`、`startupFailed` | 测试包、离线组件准备或启动失败 |
| `modeUnsupported` | 所选计时或检索模式未经主机确认。使用同版本测试包再复验 |
| `noOriginalPair`、`incompleteAudience`、`invalidAudience` | 本机无法识别两份内嵌原文、条件选择数量不符，或该组合未通过范围校验。尚未提交主机，不会重试或自动补选 |
| `grantRejected` | 主机明确拒绝本轮只读协作授权，且没有新消息、任务或模型请求 |
| `sharedInputRequired` | 普通聊天旧格式欠缺本条整题共享确认，主机返回对应的 409，未创建任务或发送请求 |
| `scopedInputRequired` | 普通聊天已明确允许整题共享，但主机识别出两份内嵌原文并要求逐段确认。未创建任务或发送请求。这条诊断仅适用于普通聊天的 `--team --shared`，不适用于 Home、旧版对照或已按段选择的请求 |
| `scopedComparisonRequired` | Home 旧版团队比较欠缺逐段选择，主机预览返回对应的 409，未创建比较任务或发送比较请求 |
| `sourceUnavailable` | Home 比较尚未提交，`source` 标出 S1 或 S2。`stage=restricted` 表示原聊天正常完成但不允许后续引用，`stage=notFound` 表示签名来源查询没有返回这条原文 |
| `delegationDeclined` | Home 勾选了 `--subagents`，问题明确要求不分工，主机在分工预检拒绝提案。没有创建比较任务，也没有派发比较请求 |
| `clarifyDelegation` | 允许分工的勾选与含糊的独做要求存在冲突。用户可在原界面取消勾选或改写问题，再主动核对。未向模型发出请求 |
| `confirmationRejected` | Home 预览已通过，确认时主机拒绝了请求。测试还会核对没有比较任务、目标消息或新增模型调用。此状态不说明限制类型 |
| `localProcessingOnly` | 问题直接要求本机处理或禁止请求云模型。Home 不能向已选订阅模型提交，关闭分工也不允许发送 |
| `planningScope` | 判断是否分工时必须发送完整问题。问题排除了这个环节，勾选分工时不发出请求。关闭分工仅可由用户重新选择并确认 |
| `privateAudience` | 共同问题限制了补充内容的接收者，主模型会看到完整问题和两份原文。两种比较方式均拒绝，未调用模型 |
| `additionalSources` | 共同问题中检测到分项材料或整段复制的已选原文。允许分工时停止预览，用户须改写问题或明确取消勾选再核对。再次选择直接比较会发送完整问题和两条原文 |
| `cloudRangeReview` | 用户对云端接收方或可发送内容有未解决的限制。两份原文的比较需要重新核对共享范围，关闭分工也不会绕过限制 |
| `sourceConflict`、`notAdmitted`、`notClaimed` | 来源冲突、其他未受理或未认领 |
| `noFrameReply`、`noFrameClarification`、`noFrameStopped` | 主机没有发出模型请求便答复、澄清或停止 |
| `operatorTimeout`、`handoffTimeout` | 未及时人工回填或交接超时 |
| `hostFailed`、`hostTimeout` | 主机已启动，未能按时交付完整报表 |

Home 选源及预览阶段的拒绝不会输出 `STEP`，`dispatched=0` 只统计比较请求，排除准备合成来源的原聊天。按不同原因记录，不计入比较模型执行失败或选择独做。脚本不会删改原文、换来源或重试。要复核旧实现中授权与问题的冲突，保留两份可用原文，使用 `home --subagents --legacy-replay --question '请自己回答，不要分工。哪家交付更早？'` 并照常提供测试包及其摘要。

同一问题先独做再允许分工时，保持 `--grants` 一致。仅对明确授权的合成材料使用 `--show-bodies`。检查两路各自的输入、开销和答案，不能把主机拒绝一次授权记成模型选择独做。
