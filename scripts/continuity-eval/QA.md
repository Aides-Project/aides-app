# 单次装载的 MLX 合成问答

把问题写成 UTF-8 JSON 数组。默认的独立问答每题只接受唯一的字符串或整数 `id` 和非空 `ask`。评分键留在另一个文件里。不要输入工作区或个人资料。

```json
[
  {"id":"first","ask":"只返回这个合成编号。VX51"},
  {"id":"fresh","ask":"本题有给出编号吗？只回答有或没有。"}
]
```

`DRIVER` 是本说明所在的工具目录，保留其中的 `qa.py`、`QA.swift`、`run.py`、`compiled_probe.py`、`MLXFixture.swift` 和 `FittedInput.swift`。可按[分步构建说明](README.md#可选的分步构建)在等待模型前构建。它可以与指定的独立测试包 `PKG` 在不同位置。使用现有完整依赖、与包匹配的 Metal 库、Aides 已验证的单个模型目录和工作区的锁脚本。安装标记、同卷克隆、可用空间和隔离条件见 [MLX.md](MLX.md)。

```sh
python3 -B "$DRIVER/qa.py" --repo "$PKG" --lock "$LOCK" \
  --archive-revision "$FULL_SHA" --cases "$QUESTIONS" \
  --mlx-dir "$MODEL" --mlx-metal "$METALLIB" \
  --variant qwen2.5-vl-3b-instruct-4bit \
  --context-length 512 --max-output 48 --thinking production \
  --out "$OUT/qa-512.jsonl"
```

- 无 Git 元数据的独立包须在系统临时目录中，并声明完整提交号。用链接工作树时省略 `--archive-revision`。工具临时独占写入一个测试文件，仅在文件身份和内容未变时收回。输出文件须尚未存在。
- 三种模式均支持 `--limit 1` 先跑第一题。请一起更新 `qa.py` 和 `QA.swift`。生成的文件只注册本模式的一个测试。外层启动器与禁网子进程各显示一次该测试，只有子进程加载权重并推理。
- `--variant` 校验 Aides 内置清单中的变体 ID，省略时按安装标记匹配。单批共用一个变体和窗口，默认 512。复测 1024 和 2048 时另起一次并另选输出文件。窗口须在 512 和该变体上限之间。默认输出上限 48。
- `--system` 指定每题共用的固定应用说明，默认为空字符串。每次请求仅含此说明与一个原始问题。题号只在 Python 整理结果时配回。没有上题消息、助手答案、用户工作区、工具、记忆或检索。问题以外不追加答题技巧。
- `--thinking production` 沿用普通 MLX 回复的模板。`--thinking off` 通过产品已有的直接回复选项请求模板关闭思考。模板可能忽略该选项。两者都只接收运行时的可见文本，遇到显式思考标签时整条结果留空。
- 默认沿用模型的采样策略。加 `--greedy` 时仅本批离线请求使用贪心解码，运行时将温度设为 0。可与两种 `--thinking` 选项分别组合。对照试验应固定问题、窗口、模板和输出上限，另选输出文件。
- 私有测试进程由 macOS `sandbox-exec` 禁用网络。若系统无法叠加限制、加载器失败或权重校验不通过，批次停止，不降级为联网模式。构建沿用已有锁和本地 Git 协议限制，请提前准备依赖。

## 按原始角色直接回放

`--raw-turns` 用来测本地模型自身能从完整对话中找回多少信息。每题只接受合成的 `id`、`turns`、`ask` 和可选布尔值 `peer`。每一对必须是两段非空原文，例如 `{"id":"demo","turns":[["选青色。","收到。"],["改用紫色。","好的。"]],"ask":"最后选什么颜色？","peer":true}`。题号和设备标记仅在输出时配回。工具不接收附件、文档、填充简写、评分键或额外系统指令。它用空系统消息、交替的用户和助手原话、最后的用户问题走 MLX 原生模板，只推理最后一轮。全程禁网，不创建聊天或运行宿主检索、规划和历史拟合。

```sh
python3 -B "$DRIVER/qa.py" --raw-turns --repo "$PKG" --lock "$LOCK" \
  --archive-revision "$FULL_SHA" --cases "$CASES" --limit 2 \
  --mlx-dir "$MODEL" --mlx-metal "$METALLIB" --mlx-window 8192 \
  --thinking off --greedy --max-output 24 --out "$OUT/raw-8192.jsonl"
```

窗口默认 8192，回复默认最多 48 个 token。逐档改为 16384、32768、65536、131072 另存输出。若模型上限为 128000，末档用 128000。超过模型上限会拒绝整批。单题超出模板窗口、历史超过 511 对或输入超过 1 MiB 会逐题报错，保留全部输入或整题拒绝，不重试裁剪。

结果用 `mode=raw-turns` 标识。`fitted` 表示已通过模板计量抵达推理前回调，真实用量看 `inputTokens`、`outputTokens`，无回执时留空。`ttft` 和 `ms` 分别计至首段非空可见文本和该次请求结束，单位毫秒。`atLimit` 比较实际用量和可用上限，`truncated` 记录运行时明确报告的截断，无法判断时留空。截断可有首段时间和用量，`result` 只保留完整可见终稿。判分需检查 `error`。

## 固定历史，只生成末轮

`--final` 还需保留同目录的 `Final.swift` 和 `MLXReplay.swift`。使用与 `run.py export` 相同的合成题库，每题包含 `id`、`ask`、`turns` 和可选 `peer`。每轮为用户和助手的固定原话，可加第三段一次性纯文本附件，也支持 fill 和 tail 简写。题号只在 Python 汇总结果时配回。

```sh
python3 -B "$DRIVER/qa.py" --final --repo "$PKG" --lock "$LOCK" \
  --archive-revision "$FULL_SHA" --cases "$DRIVER/cases.json" --limit 2 \
  --mlx-dir "$MODEL" --mlx-metal "$METALLIB" --mlx-window 4096 \
  --thinking off --greedy --max-output 24 --out "$OUT/final-direct.jsonl"
```

移除 `--thinking off --greedy --max-output 24` 并另选输出文件，即可按应用默认模板、采样和回复上限对照。移除 `--limit 2` 跑全批。窗口默认 4096，可选档位见下文。禁用额外的 `--system`。每题使用独立工作区，同一模型和窗口贯穿固定历史和提问。历史轮由主端提交并直接保存给定回答，默认配对端提问。加 `--respect-peer` 则沿用题目中的 peer，缺省时由主端提问。

末轮向 MLX 传递应用组装的原生角色与实际回复计划。遇到模板超窗，只在推理前按应用顺序移除可选上下文并复核依赖。`fitted` 表示通过模板预算并到达推理前回调。`refits` 记录再次拟合次数，`assemblyMS` 记录取得快照后的末轮组装和初次校验，均不含固定历史写入。`stage`、`seeded` 和 `error` 可定位未成功的题目。`requestedMaxOutput` 只能收窄应用上限，`atLimit` 表示计数达到实际可用上限。此模式不运行工具、后续回答审核和界面渲染。

## 测量口径

每批只预热一次，预热耗时打印为 `warmMS`。各题按输入顺序串行，经同一 MLXRuntime 的新请求独立生成。模板渲染和计数由原运行时完成。默认独立问答超窗直接报错，不裁剪、重试或换模型。每题先写入私有临时 JSONL，批次成功且题序完整后再写入指定输出。

| 字段 | 含义 |
| --- | --- |
| `id`、`result`、`error` | 原始编号、可见文本、错误类别。失败时结果为空。后续问题继续独立运行。 |
| `inputTokens`、`outputTokens` | 运行时回执的模板输入量和生成量。生成量可能含非可见 token。没有回执时为 null。达到输出上限不保证答案完整。 |
| `ms`、`ttft` | 单题开始校验至生成结束或报错的毫秒数、首段非空白可见文本回调的毫秒数。后者不含前端展示和轮询。无可见结果时为 null。 |
| `peakBytes` | 当前进程的 MLX 累计内存峰值，含预热及前题，不能当成单题增量或系统总占用。 |
| `variant`、`contextLength`、`maxOutput`、`thinking` | 本批实际模型 ID 和请求配置。 |
| `greedy` | 实际请求的贪心解码开关，默认 false。 |
| `revision`、`modelRevision` | 测试包的提交号和模型安装标记。归档提交号由调用者声明。 |

工具闭环和端到端延迟仍需各自的实验。

## 额外的本地文档对照

仅在 `--final` 合成题中，可加 `"documents":[{"name":"Archive.md","text":"…"}]`。每题 1 至 4 份不重名的纯文本，短名称只用字母、数字、下划线或连字符，扩展名为 `.md` 或 `.txt`，每份最多 32 KiB。只接受内联模拟文本。预设历史完成后，在同一测试工作区绑定测试资料库，然后提交末问。由原有本地权限与自动检索决定读取范围，不强制选择文档，也不运行额外的规划或工具循环。

`verifiedDocuments` 列出组装时已经命中且核验的文档序号，`sentDocuments` 根据最后一次拟合后的引用列出带入模板的文档序号。两者都按输入顺序从 0 开始。未获输入用量回执时，后者为 null。包含片段不表示全文完整或回答正确。未提供文档的题保持原输出格式。

```sh
python3 -B "$DRIVER/budget.py" --make "$OUT/budget.json"
# 用同一个 DRIVER 分别对基线与候选执行上面的 qa.py --final，将 --cases 设为 budget.json
python3 -B "$DRIVER/budget.py" --compare "$OUT/fixed.jsonl" "$OUT/adaptive.jsonl"
```

每档窗口单独对照。18 道开发用例覆盖直答、更正、撤销、双文档、同一来源多段和不同长度近文。首段与耗时只计完成的题，输入输出用量按已返回的回执统计。峰值为进程累计 MLX 峰值。精确命中排除达到输出上限的题。小样本 P95 仅作观察。CPU 侧可在已含测试的独立包用 `"$LOCK" swift test --disable-automatic-resolution --no-parallel --filter AdaptiveContextBudgetTests` 复验有无引用与模拟派发次数，不需要设备推理。

## 复核合成末轮的真实输入

保留原命令，给 `qa.py --final --mlx-window 4096` 加 `--capture-input`。只用无个人内容的合成题，不传评分键。逐题的 `fittedInput.messages` 按送入模型聊天模板的角色和正文排列，包含应用要求、已渲染的历史和带引用的本轮请求。它不含模板控制符、内部推理或实际设备目录。`offset` 为原始合成聊天从零开始的消息序号。附加引用的位置、来源角色、版本和截断标志见 `fittedInput.references`。省略原因见 `omitted`，不作为输入传给模型。

只有分词拟合通过、派发复核通过且有实际输入用量，才写出这一份。没有记录时不能推断已送达。若 `refits` 大于零，记录的是最后一次拟合的版本。核对 `inputTokens`、`error` 和可见回答时分开计量，不能把送达当成答对。

CPU 对照可以用 `run.py export --initial-window 4096 --capture-input`。此时同名字段记录的只是主机拟合，`normal` 为该窗口首次请求，`small` 另做估算裁剪，没有真实分词或模型调用。两种离线测量均跳过查阅规划和其他工作流，前面的对话固定为题中给出的文本。

### 窗口与历史筛选

两侧均可选 4096、8192、16384、32768、65536、131072、262144。MLX 在加载前按已核实的模型版本检查上限，超限直接报错。例如上限 128000 的模型不能测 131072。主机侧使用合成模型，可独立检查预算。扩大窗口不会放开历史权限、延长检索范围或要求填满可用空间。

用同一份工具和纯对话合成题逐个跑两版。下例使用临时归档，独立工作树去掉 `--archive-revision "$FULL_SHA"`。每次对照用新输出目录。CPU 侧没有导入内联资料的步骤，请勿用含 `documents` 的题对比两个入口。

```sh
for W in 4096 8192; do
  python3 -B "$DRIVER/run.py" export --repo "$PKG" --lock "$LOCK" \
    --archive-revision "$FULL_SHA" --cases "$CASES" --initial-window "$W" \
    --capture-input --out "$OUT/host-$W.json"
  python3 -B "$DRIVER/qa.py" --final --repo "$PKG" --lock "$LOCK" \
    --archive-revision "$FULL_SHA" --cases "$CASES" --mlx-window "$W" \
    --mlx-dir "$MODEL" --mlx-metal "$METALLIB" --respect-peer --capture-input \
    --thinking off --greedy --max-output 24 --out "$OUT/native-$W.jsonl"
done
```

下列字段只在 `fittedInput` 中。消息 ID 沿用合成对话的零起始序号，排除末问。数组按原话顺序去重，角色及实际排列仍看 `messages` 和 `references`。

- `history.count` 和 `bytes` 统计所有历史消息及其 UTF-8 正文字节。`eligible` 是主机历史索引中的消息，`recent` 和 `recentBytes` 反映近期池，`earlier` 是早期检索池。各池用途不同。
- `prepared` 是准备好的近史，`ranked` 是进入会话的历史检索项。`candidates` 合并这两个可观察集合。组装时还会抑制部分条目，或从合格原话补入任务摘录。`initial` 是初次主机拟合结果，不能把所有候选差额都归因于窗口。
- `entered` 是该样本最终留下的历史 ID，含摘录。`trimmed` 是首次结果里有、再拟合后已消失的 ID。`neverEntered` 是两次结果中均未出现的历史 ID，可能出于授权、相关性或首次预算。摘录若只保留一部分，仍算进入，具体看引用的 `truncated`。
- 仅合成回放的 `stages` 用同一组消息下标定位首次组装。deviceAction、attachment 标出旧请求对应的用户轮，restrictedReply、echo 标出受限或已登记复述的助手轮。derived 包含有来源依赖的本机问答双方，blockedHistory 是历史策略标出的受限项。taskTurns、revisionCandidates、revisions、related 分别表示任务候选、可回查的修订原话、召回的修订与关联项。rank 仅报告会话已经给分的历史项及其必选标记。priority、priorityReferences、lowerPriority 是首次拟合后的优先保留、优先引用及可优先移除位置，读取不到则省略。优先项仍会受窗口约束。对照 history.initial 和 entered 可分辨后续裁剪，不从空集推断具体拒绝理由。这些诊断不进入模型请求。
- `stages.originalMatches` 对每个已获准的原话候选只记位置、同语种词项命中数、原始匹配分和近端/依赖标志。另记首问主题词数量及几项问题分类。统计在组装后生成，未重复翻译或重排，原始分不能代替最终排名。结合 `revisions`、`priority`、`history.initial`、`history.entered` 区分未选、未保护、缩窗被裁和实际拟合。CPU 导出没有模型接收凭据。
- `budget.window` 是本样本窗口，`hostInputLimit` 和 `hostInputCost` 是主机预算与估计用量。`responseLimit` 为宿主回复上限，MLX 另记请求上限 `requestedOutput` 和按模板计量后可用的 `effectiveOutput`。实际用量见外层 `inputTokens` 和 `outputTokens`。
- `hostMS` 从末问准备计至首次校验，CPU 两档共享。`refitMS` 在 CPU 侧计缩窗检查和裁剪，在 MLX 侧计最后一次重试前的累计耗时，已包含在生成侧 `ms` 中。原有 CPU `assemblyMS` 仍累计至当档审阅完成。以上均不含前面固定对话的创建耗时。

### 只导出逐轮保留与裁剪记录

CPU 的 `--turn-trace` 单独生成一份计量文件，优先于 `--capture-input`。不写正文、题号、工作区 ID、内容摘要或版本指纹，不能拿去评分。沿用上面的隔离包和锁，`OUT` 用新目录。`--jobs 2` 只影响普通构建，省略时仍为 6。

```sh
python3 -B - "$OUT/probe.json" <<'PY'
import json, sys
turns = [["Compare two folds.", "A opens flat. B fits a pocket."], ["保留第二款，版面双列。", "收到。"]]
turns += [[f"Describe layout {n}.", "A broad margin. " * 140 + str(n)] for n in range(3)]
cases = [dict(id="alpha", turns=turns, ask="折页保留哪款，几列？", peer=True),
         dict(id="beta", turns=[["概括附件。", "已看。", "模拟附件。"]], ask="上一轮写了什么？")]
with open(sys.argv[1], "x") as out:
    json.dump(cases, out)
PY
python3 -B "$DRIVER/run.py" export --repo "$PKG" --lock "$LOCK" --jobs 2 \
  --cases "$OUT/probe.json" --initial-window 8192 --turn-trace --out "$OUT/counts.json"
```

`turnTrace` 按输入顺序每题一行。例中应有 5 轮、1 轮，首题可检查 8192 转 4096 的删减，次题可检查附件标志与受限回放。每轮 `turn` 从 1 开始，`user`、`assistant` 对应零起始消息位置 `2*(turn-1)` 与下一位。入口先核对回复归属。所有标记均来自合成回放，未判定某句是否构成有效约束。

- `indexed` 只表示本轮允许进入历史索引，`restrictedPair` 仍可能允许受限本机回放。`notIndexed` 不推断原因。另记 `excludesHistory`、`excluded`、`attachment`、`restrictedReply` 与上文各候选阶段。
- `originalBytes` 仅统计本轮两段原文的 UTF-8 总字节数。计数不包含角色模板。对准备完成的消息，`outsideKeyRange` 表示落在当前编号所指片段之外，`beforeRecentGap` 表示位于近期缺口的另一侧。两个标记只解释来源所在的位置，不把所有未入选都归因为容量不足。
- `messageGroupPriority` 按首次拟合中实际存在的消息组记录证据、较低、普通、未出现或未知。`decisionGroup` 标出须同时保留的来源，`priorityReference` 单列引用优先级。读取不到引用优先标记时 `referencePriorityObserved` 为假。
- `initialMessage`、`initialReference` 和对应的 `small…` 分开表示消息与摘录。`ChangedReference` 后缀表示至少一处摘录与原话不同。首次拟合内部步骤不可见，`initialFitSteps` 固定为 `unobserved`。之后每次实际裁剪记录在 `trims`，其中数组为消息位置。同一步移除消息又新增对应引用时，原话可能仍以摘录保留。没有历史差异的步骤也记账。Cost 是主机估算值，Bytes 是实发格式的估算字节。末步 `afterCost` 应等于 `smallCost` 且不超过 `smallLimit`。没有真实分词或推理。

### 只比较一次缩窗的两种顺序

在上述命令用 `--compare-refit` 替换 `--turn-trace`，从同一份已获准的 8192 首装计划缩至 4096。可另加 `--fitted-history` 核对自动记忆变更。仅用于合成 CPU 测量，无模型派发。A 沿用原有 `trims`。B 仅在普通回复中将与用户主题没有共同词的可选整轮移入已有的较低优先级，跳过已保护的证据、直接跟进、资料限制和历史缺口。项目对话沿用原有起草能力，涉及项目操作的计划不参与。

`refit.reason` 为 `compared` 时，`anchors` 表示可用的用户主题位置，`paired` 标记直接采纳和其相邻提议所在的两轮，`background` 是试验中降低优先级的轮次。三者均以用户消息从零起算。未证明采纳的紧邻回应只保留普通优先级。`saved` 和 `displaced` 是相对 A 多保留和少保留的逐角色位置。`outsideFocus`、`otherIdentifier` 和 `lostFocus` 分别标记新增的非锚点非采纳用户轮、新增的其他编号用户轮和失去的锚点或采纳用户轮。位置差异不能直接算作正确率。两个分支引用须一致，重新核对派发和材料，禁止加入首次计划外的消息。`cost` 为主机估算，`bytes` 按主机序列化统计。其余原因仅记录未比较的条件。

### 核对近史上限

分别核对近史的两个上限。先运行字节组，5 对合计 24000 字节应保留 5 对，加一个字节应保留末 4 对，4 对合计 25200 字节仍应保留 4 对。单独加 `--pairs` 生成并检查 512 对短对话，合计 6034 字节，近期池应有末 511 对。检查的是 `recent`，早期原件仍可能按问题相关性以摘录形式进入。长组会逐轮写入和校验，耗时较长。

```sh
python3 -B "$DRIVER/capture-check.py" --make "$OUT/bytes.json"
python3 -B "$DRIVER/run.py" export --repo "$PKG" --lock "$LOCK" \
  --archive-revision "$FULL_SHA" --cases "$OUT/bytes.json" --initial-window 32768 \
  --capture-input --out "$OUT/host-bytes.json"
python3 -B "$DRIVER/capture-check.py" --check "$OUT/host-bytes.json"
python3 -B "$DRIVER/capture-check.py" --pairs --make "$OUT/pairs.json"
python3 -B "$DRIVER/run.py" export --repo "$PKG" --lock "$LOCK" \
  --archive-revision "$FULL_SHA" --cases "$OUT/pairs.json" --initial-window 32768 \
  --capture-input --out "$OUT/host-pairs.json"
python3 -B "$DRIVER/capture-check.py" --pairs --check "$OUT/host-pairs.json"
```

### 普通末轮模板对照

在相同的 `--final` 题目上保持模型、窗口、采样和输出上限一致。默认 `--thinking production` 由当版应用按本轮材料和本地模型决定。`--thinking template` 对照采用模型模板默认行为，仅保留展示协议所需的闭合。`--thinking off` 请求直接回答。三次分别记录 `direct`，该值是传给模板的请求，不能证明模型一定照做。没有成稿时分别核对停止原因、是否达到上限、用量和已发送的次数。所有选项只影响此次独立复验。

### 首次选材的定位

同一条 `export --turn-trace` 命令在包含观察点的 Debug 测试包中给出 `observedSelection=true`。`linkedOriginal` 只记本轮按同一主题共同细节额外提高优先级的原始位置，不能证明已经采纳或执行。最后一次组装的 `beforeFit` 和 `beforeReferenceFit` 表示进入预算计算的角色消息和引用。`taskSuppressed` 只表示普通引用候选被抑制，原文仍可能以明确任务引用或角色消息入选。`promoted`、`deprioritized`、`favored` 分别是优先保留消息、较早移除的轮次和优先引用。`removedBeforeFit` 表示准备后未进预算。`lostInitialMessage` 和 `lostInitialReference` 表示进入预算但没有以同一形式到达首装，也应核对是否改以另一形式保留。后续逐步删除仍在 `trims`。首装阶段未记录逐步成本，不能从两端差异推算删除顺序。

`requestOmissions`、`withheldCopies` 只列被本次明确排除及受牵连副本的用户消息位置，从 0 开始。`unresolvedOmission` 说明本次限制无法定位。旧主机缺失的字段不会推作零。`restrictionReasons` 区分本次选择、附件、整段禁用、限定轮、派生来源、继承限制与来源种类。原有 B 实验的 restricted 仍是跳过，不能计作比较。测试仅以合成聊天运行，不进入正式构建或持久记录。
