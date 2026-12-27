# 单次装载的 MLX 合成问答

把问题写成 UTF-8 JSON 数组。每行只接受唯一的字符串或整数 `id` 和非空 `ask`。评分键留在另一个文件里。不要输入工作区或个人资料。

```json
[
  {"id":"first","ask":"只返回这个合成编号。VX51"},
  {"id":"fresh","ask":"本题有给出编号吗？只回答有或没有。"}
]
```

`DRIVER` 是本说明所在的工具目录，保留其中的 `qa.py`、`QA.swift`、`run.py` 和 `MLXFixture.swift`。它可以与指定的独立测试包 `PKG` 在不同位置。使用现有完整依赖、与包匹配的 Metal 库、Aides 已验证的单个模型目录和工作区的锁脚本。安装标记、同卷克隆、可用空间和隔离条件见 [MLX.md](MLX.md)。

```sh
python3 -B "$DRIVER/qa.py" --repo "$PKG" --lock "$LOCK" \
  --archive-revision "$FULL_SHA" --cases "$QUESTIONS" \
  --mlx-dir "$MODEL" --mlx-metal "$METALLIB" \
  --variant qwen2.5-vl-3b-instruct-4bit \
  --context-length 512 --max-output 48 --thinking production \
  --out "$OUT/qa-512.jsonl"
```

- 无 Git 元数据的独立包须在系统临时目录中，并声明完整提交号。用链接工作树时省略 `--archive-revision`。工具临时独占写入一个测试文件，仅在文件身份和内容未变时收回。输出文件须尚未存在。
- `--variant` 校验 Aides 内置清单中的变体 ID，省略时按安装标记匹配。单批共用一个变体和窗口，默认 512。复测 1024 和 2048 时另起一次并另选输出文件。窗口须在 512 和该变体上限之间。默认输出上限 48。
- `--system` 指定每题共用的固定应用说明，默认为空字符串。每次请求仅含此说明与一个原始问题。题号只在 Python 整理结果时配回。没有上题消息、助手答案、用户工作区、工具、记忆或检索。问题以外不追加答题技巧。
- `--thinking production` 沿用普通 MLX 回复的模板和采样策略。`--thinking off` 通过产品已有的直接回复选项请求模板关闭思考。模板可能忽略该选项。两者都只接收运行时的可见文本，遇到显式思考标签时整条结果留空。
- 仅问答模式的私有测试进程由 macOS `sandbox-exec` 禁用网络。若系统无法叠加限制、加载器失败或权重校验不通过，批次停止，不降级为联网模式。构建沿用已有锁和本地 Git 协议限制，请提前准备依赖。

## 测量口径

每批只预热一次，预热耗时打印为 `warmMS`。各题按输入顺序串行，经同一 MLXRuntime 的新请求独立生成。模板渲染和计数由原运行时完成。超窗直接报错，不裁剪、重试或换模型。每题先写入私有临时 JSONL，批次成功且题序完整后再写入指定输出。

| 字段 | 含义 |
| --- | --- |
| `id`、`result`、`error` | 原始编号、可见文本、错误类别。失败时结果为空。后续问题继续独立运行。 |
| `inputTokens`、`outputTokens` | 运行时回执的模板输入量和生成量。生成量可能含非可见 token。没有回执时为 null。达到输出上限不保证答案完整。 |
| `ms`、`ttft` | 单题开始校验至生成结束或报错的毫秒数、首段非空白可见文本回调的毫秒数。后者不含前端展示和轮询。无可见结果时为 null。 |
| `peakBytes` | 当前进程的 MLX 累计内存峰值，含预热及前题，不能当成单题增量或系统总占用。 |
| `variant`、`contextLength`、`maxOutput`、`thinking` | 本批实际模型 ID 和请求配置。 |
| `revision`、`modelRevision` | 测试包的提交号和模型安装标记。归档提交号由调用者声明。 |

这里测量原模型问答能力。App Server 组装、授权、工具闭环和端到端延迟仍需各自的实验。
