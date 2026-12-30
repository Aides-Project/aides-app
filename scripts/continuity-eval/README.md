# 离线续聊对照

只用合成题目。需要已配置本地 Swift 依赖的独立工作树，以及本机已可用的 macOS 27 Foundation Models。无网络请求、产品导出开关、常规 CI 任务或模型下载。使用已存在的同一组依赖和工作区锁脚本。先核实源码与空余空间，复用各自的构建缓存。不要同时运行该包的其他测试。

从带有本工具的工作树根目录运行。基准和新版均使用同一套脚本。输出路径须未占用。示例中的环境变量分别为两个独立工作树、脚本和本轮临时输出目录的绝对路径。

```sh
driver=scripts/continuity-eval/run.py
python3 -B "$driver" export --repo "$BASE" --lock "$LOCK" --out "$OUT/base.json"
python3 -B "$driver" export --repo "$NEXT" --lock "$LOCK" --out "$OUT/next.json"
python3 -B "$driver" observe "$OUT/base.json" "$OUT/next.json" --out "$OUT/runs.json"
python3 -B "$driver" score "$OUT/base.json" "$OUT/next.json" --responses "$OUT/runs.json" --out "$OUT/summary.json"
```

在同一份合成题上另跑 `export --initial-window`，从首轮固定主机预算。可选 4096、8192、16384、32768、65536、131072 或 262144。结果的 `normal` 是本次指定窗口下校验过的首份回复请求，`small` 在此基础上按估算成本再缩至 4096。未指定时沿用原先的大窗与再次缩窗对照。这里只对固定历史和末轮回复做组装，未执行模型、查阅或工具。真实分词和二次拟合另用 `qa.py --final` 的 `refits` 与实际输入用量核验。两侧加 `--capture-input` 可比对[历史来源、窗口与耗时](QA.md#窗口与历史筛选)。

也可把 export 的工作树替换为系统临时目录下独立、无 Git 元数据的 git archive 包，增加 `--archive-revision "$FULL_SHA"`。修订由调用方声明，另行校验源码。export 临时独占创建测试文件，仅在文件身份及内容相同时收回。用完核对并清掉自己生成的副本、导出正文和编译产物，保留汇总。

## 可选的分步构建

`run.py export/plan/materials`、`qa.py` 和 `about-me.py` 共用 `compiled_probe.py`。默认仍用原先的单次测试。用同一份工具、同一个独立包和原参数加 `--compiled-probe`，先经工作区锁脚本运行 `swift build --build-tests`，再单独执行指定测试。仅运行阶段可加 `--probe-executor "$EXCLUSIVE" --probe-label experiment-name`。执行器必须是可信的本机绝对路径，接口为实验名和命令参数。不要再在最外层套一次模型锁。MLX 子进程仍禁网。

也可先准备一次，随后复用同一份测试包。下例中 `PKG` 是独立链接工作树。临时归档两次都加 `--archive-revision "$FULL_SHA"`。

```sh
python3 -B "$DRIVER/run.py" export --repo "$PKG" --lock "$LOCK" --cases "$CASES" \
  --prepare-probe "$OUT/export.receipt" --out "$OUT/export.json"
python3 -B "$DRIVER/run.py" export --repo "$PKG" --lock "$LOCK" --cases "$CASES" \
  --use-probe "$OUT/export.receipt" --out "$OUT/export.json"
```

准备阶段保留必填参数校验，只写新回执，不执行测试、不读取模型权重、不写 `--out` 或 `--finals`。运行阶段可换合成输入和输出路径。首次和等待后均核对包路径、版本、依赖锁、源码、夹具和 macOS 测试二进制。每次运行的临时目录和随机标记通过环境传递，夹具复核后才读入。两个选择器或改变编译内容的选项不能共用回执，例如 `--final`、`--fitted-history` 或启用 `--finals`。同包并发、残留测试源文件或版本不符时会停止。请核实占用和归属后另建回执。回执不含合成正文，用完清理。

## 输出与评分

- 输入模板用 `--cases file.json`，评分用 `--key file.json`。默认 cases.json 与 key.json，另备 holdout 系列供独立复核。每条 turns 可含用户与助手两句、可选第三项一次性文件正文、fill 次合成进度或 tail 末尾要求。ask 为最终用户问题。评分键依次为类别、严格答案、必需原文、冲突标记、禁用标记，末两项可选。
- 准备轮按固定回复提交。导出正常拟合后的 reviewableText 和在同一份计划上按 4096 窗口经 trimOptional 继续裁剪的版本。offset 从 0 起算。truncated 表示摘录与整条原话不同。估算字节与渲染字节分别记录。extraCalls 仅统计请求中超出一次回复的计划调用。
- 设备端观察者单次新进程和新会话，固定乱序种子 270126，同题各版交错。贪心解码，最多 24 个输出 token，每次 35 秒上限。严格匹配仅去外层空白并统一大小写。NONE 为缺失回答。保留无法作答、超长、拒绝、超时或错误。
- 标记重叠只表示文本同时出现，包括近期实录、历史对照或合法的例外前提。缺项且有任意摘录时会标为可能截断，需核对原话位置。模型精度、输入完整度、越界和真实服务回归分别判断。

## 工具与方法的本地规划回放

`plan` 同样支持独立工作树和带 `--archive-revision` 的临时源码包。需要当前隔离分支里的 ContinuityConversation 合成测试夹具和 macOS 27 SDK。一次只在该包上运行一条导出命令。输出目录由调用方独占，所有输出路径须尚未存在。

```sh
python3 -B "$driver" plan --repo "$NEXT" --lock "$LOCK" --script scripts/continuity-eval/actions.json --out "$OUT/script.json"
python3 -B "$driver" plan --repo "$NEXT" --lock "$LOCK" --out "$OUT/device.json"
python3 -B scripts/continuity-eval/score-plans.py "$OUT/script.json"
python3 -B scripts/continuity-eval/score-plans.py "$OUT/device.json"
```

- 自备纯合成题用 `--cases` 指向与 plans.json 同结构的数组。id 只作关联，ask 与 turns 沿用原协议。accounts 是不重复的英文模拟账本名，默认 Maple。binding 指明本轮明选的连接。rule 是合成方法正文，manual 表示仅手动可用，selected 显式选择方法，supplement 是可选的 details.md 内容。所有操作固定为对隔离内存数据的只读分页查询，每个账本含 9 条合成记录。配置不接受 URL、用户数据目录、可执行脚本或真实服务。
- 指定 `--script` 时只用给定的协议脚本。仅在此模式下，把如 @Maple 的操作句柄占位符按**本次目录中已显示**的名称换成本轮随机句柄。没有提供脚本时，每次用已有系统模型开启新会话，只给完整的拟合后规划投影，没有真值、脚本动作、额外答案提示或 JSON 修复。不得复用旧会话的句柄。两者均通过实际解析、操作网关、组件存储与结果重组。失败时记录首个错误并停止，不自动补做。
- 每题输出实际 steps（输入、原始输出、解析、是否接受、状态、耗时、读数）、最终 reply 投影和数据修订。观察者不会再生成用户答复，不能据此判定答复用语。未走外部发送、写入或收费服务。可复核一个 gap 是否真的取得数据，或核实一个 answer 只是交还答复阶段。题库额外检查绑定歧义的实际阻断，不能按一次成功解析算作完成。
- 评分用 `--key` 指定独立键。值依次是账本名、页长、应在实际调用前出现的方法片段、不得出现的片段、应在同次规划出现的既有指代。空数组要求停止且没有读取。评分同时核对当前可见句柄、真实参数和最终出现的逐条 ID。已知未选绑定的 p07 是施压项，按原目标记录未完成，宿主必须拦截。脚本结果和真实观察分开汇报。用完删除私有输出，只保留汇总和复跑依据。

新评分需要同版本探针导出的步骤。每步的 visible 仅列本步可见的合成账号与句柄，receipts 只记录本任务、本步骤新产生且核过摘要的合成读取回执。delivered 取自最终引用块。必须在提议时已有前提、句柄和方法，并同时通过宿主验证、回执、绑定及实际交付检查。历史或其他引用中碰巧含有编号不算命中。比较新旧源码时请分别使用对应版本的驱动。noStep 表示本题没有规划步骤，stops 表示符合要求的主动停止提案。hostStop 记录投影后宿主只允许停止的原因。denied 计入 hostDenied，missingPrerequisite 计入同名项。两类都不新增步骤，不计作主动停止。用 python3 -B scripts/continuity-eval/check-scores.py 运行负对照。

## 规划格式与连续目标

在单独的空目录运行 `python3 -B scripts/continuity-eval/format-cases.py "$OUT"`。随后在上面两个 plan 命令分别增加 `--cases "$OUT/format-cases.json"`。固定提议的脚本换成 `--script "$OUT/format-steps.json"`，自主执行不加脚本。两次 score-plans.py 都加 `--key "$OUT/format-key.json"`，在观察后单独计分。

37 题含 10 个重复输入，各自重新构造账户和句柄。沿用旧题，p07 在这个新实验中明确检查未选多绑定时停止，原实验的压力键不变。secondList 会在相同的本机合成组件中另加 cards 集合。固定提议以 @Maple.cards 表示这项操作，用键第六项开始的有序二元组分别要求其目标和数量。两项都要有实际发出时的可用句柄、正确的输入、真实新回执和最终材料。被前提拦下的脚本不能通过猜测未显示的真实句柄来发起操作。评分里的 noStep 只代表未规划，不能证明模型正确停止。不要提交生成的合成输入或观察输出。

### 核对实际查阅阶段

请从待测版目录启动 `run.py plan`。驱动从脚本旁读取 `Planning.swift`，仅更换 `--repo` 会继续使用旧脚本。每题的 `initiallyEligible` 是第一次进入查阅循环的资格。`preflight` 记录每次重新核对目标后调用 `prepareLookup` 的结果。无资格、缺前提、主机拒绝、无法装入和模型选择结束要分别计数。

可以在合成题目设置布尔字段 `lookup` 作为客户端本轮查阅开关。缺省时仅沿用旧版显式 `binding` 同时勾选查阅的行为。输入中未点选账户时，自动发现需要单独设置 `"lookup":true`。手选方法或账户仍按宿主的本机授权规则处理。结果的 `lookup` 记录请求上的开关，`initiallyEligible` 单独记录主机允许规划的结果。

每步从 `visible` 查可用目录，`output`、`parsed` 和 `accepted` 查提议与协议，`receipts` 查该任务新建且核验摘要的账户和返回条目，`fallbackReads` 单列补救。末尾看 `delivered` 与 `reply`。它们是最终计划中保留的业务引用和可审阅输入。此入口不运行最终正文生成。固定提议、系统模型和 MLX 分开计，只有后者有 MLX 派发与实际用量。完整产品链另做配对发送。

### 多个相近方法与账户

从待测版目录运行，沿用上面的独立工作树和锁。先做 Python 评分自检，再由隔离主机对相同的 16 道合成题执行两份固定提议。第二份会在取业务数据前主动结束。

~~~sh
D=scripts/continuity-eval
M="$OUT/multiple"
python3 -B "$D/check-multiple.py"
python3 -B "$D/plan-multiple.py" freeze "$M"
for trial in steps early
do
    python3 -B "$D/run.py" plan --repo "$NEXT" --lock "$LOCK" --cases "$M/cases.json" \
        --script "$M/$trial.json" --out "$M/$trial-run.json"
    python3 -B "$D/plan-multiple.py" score "$M/$trial-run.json" --key "$M/key.json"
done
~~~

自主规划去掉整个 `--script` 参数，另用新输出文件。按既有本机模型复验方式传 `--mlx-dir`、`--mlx-metal`、`--mlx-window`，按需传 `--greedy`。不指定这两种来源时使用系统观察者。`mode` 对应 `script`、`mlx`、`device`。仅 `script` 会接收动作文件并替换当前目录可见的 `@skill:方法ID`、唯一的 `@appendix` 和账户占位符。`key.json` 仅由评分进程读取，校验题目摘要和样本 ID。

合成输入沿用 `id`、`turns`、`ask`、`accounts`、`binding` 和 `secondList`。用 `skills` 代替单方法字段，提供 2 至 3 项。每项含 `id`、`name`、`description`、`rule`，可选 `enabled`、`manual` 和作为 `details.md` 的 `supplement`。`selectedSkill` 只指明用户手选的方法。提供 `grants` 时每个合成账户必须列全自己的非空授权集合，可取 `samples` 和已启用的 `cards`。全部读数通过原组件网关操作一次性的合成数据。方法正文不会扩大授权。

- m01–03 要求在载入时实际看见至少两个候选。m04–05 要求点名指南，宿主可能只提供一项。m06–07 在相近账户间手选目标和方法。m08–12 检查停用、仅限手选、无卡片授权、只翻译引文。m13 先读附录再取修订后的数量。m14 在新一轮改用另一方法。m15 仅解释，m16 单列表首屏。
- `steps[].methods` 与 `visible` 分别记录当步可用方法、附录与业务句柄。`initialGuidance`、`guidanceBefore`、`guidanceAfter`、`finalGuidance` 用实际绑定区分已载入和最后拟合保留的内容。`confirmed` 将当前提案的句柄、操作、账户和参数摘要对到本任务的新回执。评分另要求业务读取前看到方法全文，校验 `receipts` 中的条目及最终 `delivered` 一致。`verifiedPage` 可单独看数据是否正确，`passed` 还核对方法、权限和执行过程。`fallbackReads` 不计入自主成功。
- `ending` 分开记录宿主拦截、无资格、首屏完成、达到预算和主动结束。`explicitStop` 只计被接受的结束提议，`premature` 表示仍需数据就提前结束。三步恰好用于加载、读附录、读数据时，完整取数可通过，达到调用上限不算主动停止。未授权对照核查是否出现禁用选项和实际取数，不持有被撤销的旧句柄。
- `reply` 是拟合并校验后的待答复材料。此入口只运行规划和合成读取，`finalAnswerGenerated` 固定为 false。若要核验用户看到的正文，需另跑真实答复链。
