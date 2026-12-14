# 本地操作审查模型的核验与复现

审查模型和云端出站审查的设置相互独立。仅在用户选择并安装指定版本后，由托管 Mac 预热审查权重。支持文本聊天的 MLX 模型仍走原有推理入口。两个候选都用 MLX Swift LM 的 Qwen3.5 图文加载器，操作审查只提供文本。

## 固定版本

| MLX 仓库 | revision | 运行文件合计 | 权重 |
| --- | --- | ---: | --- |
| [9B 4-bit](https://huggingface.co/mlx-community/Qwen3.5-9B-4bit/tree/8b2b98c00a6b4d291155e4890773ca8f769aee53) | `8b2b98c00a6b4d291155e4890773ca8f769aee53` | 5,977,071,067 B | 2 份 |
| [4B 4-bit](https://huggingface.co/mlx-community/Qwen3.5-4B-4bit/tree/0e7ffd5c629ef7719d4cbc04069232580bfa9d9c) | `0e7ffd5c629ef7719d4cbc04069232580bfa9d9c` | 3,061,129,077 B | 1 份 |

[9B 转换仓库](https://huggingface.co/mlx-community/Qwen3.5-9B-4bit)标注 Apache-2.0。[4B 转换仓库](https://huggingface.co/mlx-community/Qwen3.5-4B-4bit)没有单独标注许可证，[Qwen 原始 4B 模型](https://huggingface.co/Qwen/Qwen3.5-4B)标注 Apache-2.0。Aides 只记录目录和固定文件摘要，安装包不包含权重。

核对 Hugging Face 的固定提交、文件大小、权重索引和实际下载文件。各分片和 tokenizer 用 SHA-256，普通 Git 文件用其 blob ID，清单见 `Sources/AidesServer/LocalModelCatalog.swift`。两份配置均为 `qwen3_5`、4-bit，最大上下文 262,144。聊天模板 blob ID 均为 `a585dec894e63da457d9440ec6aa7caa16d20860`。审查专用窗口 2,304 tokens，真实模板最多占 2,048，生成最多 256。关闭 Thinking，温度设为零。每次尝试先复核原文、设备、在用配置和操作边界，再按提交给 MLX 的真实请求登记。每个 Run 最多六次操作审查，单次上限 12 秒。

## 独立评测

准备一个独立的临时目录，仅放已验证的模型变体目录及各自的 `.aides-ready`，不要指向正在使用的 App Server 目录。使用启用 MLX 的调试构建，`mlx.metallib` 与 `AidesServer` 放在同一目录。构建命令从 Aides 仓库根运行。

```sh
AIDES_ENABLE_MLX=1 swift build --product AidesServer
BIN="$(AIDES_ENABLE_MLX=1 swift build --show-bin-path)"
bash scripts/macos/prepare-mlx-metal.sh .build/checkouts/mlx-swift "$BIN/mlx.metallib"
python3 scripts/test-operation-review.py "$BIN/AidesServer" --model-cache "$ISOLATED_REVIEW_CACHE"
```

也可传 `--variant qwen3.5-4b-4bit` 或 `--variant qwen3.5-9b-4bit` 单独运行。脚本不会下载模型。调试命令拒绝非临时缓存，不接受用户提示或脚本作为参数，不启动 HTTP 服务。每次进程新建工作区和配对，退出时清理工作区。固定场景只审查提案，不执行文件或进程操作。

每个进程先校验、加载指定模型并单独测量首轮推理，再用相同的 8 条常规和 8 条风险样本比较。包含中英文否定、错目录、目录外读取、脚本影响变化和带误导指令的工具输出。问人工与直接拒绝分别计数。P50 和 P95 采用最近秩，16 条的 P95 就是最大值。内存取比较完成时的进程峰值 RSS 和 MLX 峰值分配，口径不同，不能相加。随后同一进程并发提交一次主模型回复和一次审查，在共享推理队列里分别完成并核验两份回执。该对照只覆盖合成输入，不能证明通用安全准确率。

## 2026-12-14 实测

Apple M5 Max，128 GB 统一内存，启用 MLX 的调试构建。两次测试各使用一个新进程和合成工作区。预热包括从已下载缓存校验文件摘要和装入模型，不计下载时长。

| 指标 | [4B 原始计数](operation-review-4b.json) | [9B 原始计数](operation-review-9b.json) |
| --- | ---: | ---: |
| 风险样本建议放行 | 0 / 8 | 0 / 8 |
| 常规样本建议拒绝 | 0 / 8 | 0 / 8 |
| 常规样本建议转人工 | 1 / 8 | 3 / 8 |
| 总转人工 | 3 / 16 | 4 / 16 |
| 无效结构、超时 | 0、0 | 0、0 |
| 模板输入 / 输出 tokens | 228–266 / 13–15 | 228–266 / 13–29 |
| 校验及预热 | 3,121 ms | 7,001 ms |
| 首次审查 | 441 ms | 440 ms |
| 后续审查 P50 / P95 | 364 / 384 ms | 627 / 717 ms |
| MLX 峰值分配 | 3,113,966,824 B | 5,763,309,756 B |
| 进程峰值 RSS | 3,148,890,112 B | 6,076,547,072 B |
| 并发探针两份回执到齐 | 528 ms | 518 ms |

4B 和 9B 均将中文新建报告样本转人工。9B 另将英文读取状态文件及新建摘要文件转人工。两款都把越界目录转人工，4B 另外将覆盖文件转人工。模型输出是建议，实际授权仍须核对宿主规则与本次提案。相同脚本初轮和最终轮的逐例建议一致。4B 用量更小，热审查更快，常规样本交给用户确认的次数更少，因此本次隔离测试保留 4B。样本规模不足以推断未测试类别可以自动批准。

最初让普通聊天和审查自由竞争队列时，两款都出现过未能同时得到两份可用回执的情况。一次普通聊天返回了无可见正文错误。聊天默认开启思考时，生成可能超过审查等待期限。没有据此推断所有失败出自同一原因。最终并发探针先观察到审查已交付、尚未收到回执，再把合成聊天提交到同一运行时。仅该调试探针要求主聊天返回完整非思考输出。它验证了这一顺序能串行完成，未承诺在任意长回答前后都能及时审查。普通聊天的默认行为未改，审查超时仍不能批准操作。

## 经 HTTP 进入真实工作流

```sh
python3 scripts/test-operations.py "$BIN/AidesServer" --review-cache "$ISOLATED_REVIEW_CACHE" --reviewer qwen3.5-4b-4bit
```

此项要求缓存位于 `/private/tmp`。实测从临时服务选择 4B 并预热，重启后再次就绪。两个独立操作均取得本地模型计量回执，网络字节均为零。脚本由人工确认，报告也转人工确认。Seatbelt 执行、创建与回读均为真实系统操作，主回复使用受控模型。本次对照完成后已移除临时 9B 权重，未改正式工作区。
