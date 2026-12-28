# 离线 MLX 规划回放

在已备好 SwiftPM 依赖的独立工作树内执行。沿用 `plan` 的合成输入、操作和独立评分键。不给本次回放传 `--script`，评分另开进程。省略所有 MLX 参数仍使用原有设备观察者。

```sh
driver=scripts/continuity-eval/run.py
python3 -B "$driver" plan --repo "$PWD" --lock "$LOCK" \
  --cases "$CASES" --mlx-dir "$MODEL" --mlx-metal "$METALLIB" \
  --mlx-window 8192 --out "$OUT/plan-mlx.json"
python3 -B scripts/continuity-eval/score-plans.py "$OUT/plan-mlx.json" --key "$KEY"
```

- `LOCK` 是工作区的 with-aides-lock 绝对路径。源码归档另加 `--archive-revision` 和完整修订号。输出须在模型目录外，文件必须尚不存在。
- `MODEL` 指向 Aides 已安装的单个模型目录，须有原始 `.aides-ready`、配置和全部模型文件。修订号须能唯一匹配应用内置模型清单。窗口默认 8192，不能超过该变体的上限。只用现有依赖与模型，MLX 模式限制 Git 使用本机文件协议。
- `METALLIB` 指向同版构建已有的 `mlx.metallib`。macOS SwiftPM 先运行指定测试，再从独占的临时目录启动同一测试加载器，旁边链接 Metal 库。只支持保留过滤参数的 swiftpm-testing-helper。MLX 回放进程由 sandbox-exec 禁网，加载器或隔离失败会中止批次。
- 临时目录和模型须在同一 APFS 卷。预检和准备模型时需有至少 4 GiB 空闲，这无法保证冷构建一定够用。只对清单列出的文件和安装标记调用 clonefile，一次核对克隆中的文件大小、配置和摘要。克隆失败即停。应用安装状态、调用账本和合成连接器都在临时目录，真实模型目录仅作读取。正常结束或命令失败后驱动回收临时目录及本次生成且未被改动的探针。

## 解读一次回放

每题使用独立工作区和绑定。固定历史回答按相同本机模型及窗口写入合成夹具，不消耗推理。当前题经 TurnSession 规划，由 TurnPreparation.lookup 和 ModelGateway 把结构化 ModelContext 交给 MLXRuntime。模型按自身模板渲染，默认沿用正式输出上限及采样配置。首次调用可能含冷载入开销，后续可复用进程内模型。

做采样对照时，在上面的 `plan --mlx-dir` 命令加 `--greedy` 并另选输出文件。此开关仅将本批 MLX 规划温度设为 0。批次 `greedy` 和每个 `mlx.greedy` 均记录是否开启，默认 false。两组都沿用规划的完整输出要求和关闭思考的模板请求。运行时丢弃思考事件，若可见输出仍带显式思考标记，该步记为 `reasoningDelimiter`，不保存原文，按无效提议处理。不会改用其他采样配置重跑。

每步 `input` 是最终计划的可审阅投影，模板实际 token 数在 `mlx.inputTokens`。仅当模板超窗且尚未派发时，探针可按 ContextPlan.trimOptional 的次序收窄可选内容，重验依赖后在同一截止时间内再试。`mlx.refits` 记录次数。此项是测试侧压力检查，不能由此推断生产补查自动重试。必要输入放不下时查看 `unavailable` 或 `modelError`。

贪心对照使用测试客户端，账本在套用模板前登记派发，模板拟合后再核验来源、权限和期限。若这时超窗，已登记的调用不再重试，可能出现 `dispatched=true`、`received=false`。比较规划准确率时单列两组超窗、重新拟合及超时的样本。这个对照不适合测生产派发延迟。

判读时把几个阶段分开。

1. `admissionError` 表示收件失败。没有步骤可能源于宿主未规划或输入超限，不能算模型主动停读。
2. `mlx.dispatched` 和 `mlx.received` 来自该次尝试的真实规划账本。`calls` 计实际派发。`status=timeout` 不接受迟到输出，即使已收到计量回执。回退读取另见 `fallbackReads`。
3. `mlx.remainingMS` 为进入调用时的剩余时间。`mlx.callMS` 是从进入调用到返回或取消完成的墙钟耗时，含装载、模板、拟合、派发校验与计量。`elapsedMS` 另含本步提议核验、读取或回退。结构化取消会等待任务退出，用时可能超过期限。这里没有客户端首字指标。
4. `accepted`、`verified`、`receipts` 和 `delivered` 分别核对提议获准、核验数量、本步绑定的新增实际回执和最终回复计划所含材料。脚本只生成规划决策及回复计划，不生成面向用户的最终回答。凭最终计划不能证明模型已正确作答。

## 关于我 · 合成起草

当前版本已停用称呼的新填和选用。下述流程保留用于核查旧版行为。当前主机收到非空 `profileWrites` 时，首笔新填应在 `write` 阶段被拒绝，不生成草稿。重放输入不能开启旧版授权。旧记录恢复、已受理请求回执和历史隔离使用 `AboutMeRouteTests`、`AboutMeOutboundTests` 和 `IntegratedStorageTests` 验证。

使用同一份合成 JSONL 输入。CPU 入口为 `scripts/test-about-me.sh 输入.jsonl 输出.jsonl`，仅使用调试构建的进程内接收器。模型版在预留时段运行以下命令。

CPU 脚本在检测到已有 MLX 调试模块时自动复用独立的 `.build/about-me-cpu`。首次切换需单独编译，离线环境可用 `AIDES_SWIFT_CACHE` 指向隔离准备好的 Swift 包缓存。原有 MLX 产物不会被移动或清除。

```sh
python3 -B scripts/continuity-eval/about-me.py --repo "$PWD" --lock "$LOCK" \
  --cases "$CASES" --mlx-dir "$MODEL" --mlx-metal "$METALLIB" \
  --mlx-window 8192 --out "$OUT/receipts.jsonl"
```

每行包含字符串 id、kind（draft 或 hostOnly）、language（zh-Hans 或 en）、userText、profileWrites（字符串或 null 的数组）、selectedRevision（第几次写入后选择，从 1 起，null 表示不选）、布尔值 replayUsedSelection 和 route（localReply 或 cloudReply）。清除已有值用 null。各行的主机库和配对身份独立。记录的序号、标签和评测选项不会作为模型请求的一部分。

模型版仅对 draft 和 localReply 同时成立的行加载 MLX，执行主机的真实消息受理、运行时和本地生成。hostOnly 和 cloudReply 始终使用隔离接收器。不得用真实账户、个人消息、订阅或网络。

offline-mlx 的计量文件不含回复正文或模型中间内容。到达运行时的行包含 draft 观测结果。committed 表示主机确实保存了本次助理消息，characters、containsMarker、containsHan、containsLatin、endsSentence 和可选的 containsSelectedName 只用于检查已保存的成稿。elapsedMS 从启动任务运行时计至回读主机状态，含可能的首次模型加载。localCalls 取主机已派发记录，settledCalls、inputTokens、outputTokens 取已结算的调用。失败也可能有真实计量。

核对 completed 与 draft.committed，并检查正文非空、无控制分隔符。字数、句末标点和是否使用了所选称呼无法单独证明成稿质量，尤其是用户当次另指定称呼时。selectedNameBlocks 和 noAdditionalContext 仅对 isolated-receiver 的本地接收器有效。报告只使用计数、状态和耗时。

#### 仅限隔离合成验收的成稿核读

需要核对成稿语义时，在上面的命令显式加 `--finals "$PRIVATE/finals.jsonl"`。使用工作树外的私有目录和未占用的文件名。默认关闭。调试工具按 0600 独占新建文件，每行只含 `id` 和 `text`，用唯一的合成输入 id 与计量文件关联，不按行号配对。不要打印、上传或提交成稿。核读完删除私有副本。

仅允许单次本地回复正常结束、实际计量已结算、主机已为本轮保存助手正文的行。导出从主机回读最终消息，不能读预览。出错、撤销、截断、缺少停止证据、控制标记、内部流事件、多次派发、工具、云请求和模拟接收器均无成稿行。即使分段正确，夹有内部流事件的回答也不供导出。缺行不等于没有派发或没有保存，按计量文件核实。
