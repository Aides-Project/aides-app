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

也可把 export 的工作树替换为系统临时目录下独立、无 Git 元数据的 git archive 包，增加 `--archive-revision "$FULL_SHA"`。修订由调用方声明，另行校验源码。export 临时独占创建测试文件，仅在文件身份及内容相同时收回。用完核对并清掉自己生成的副本、导出正文和编译产物，保留汇总。

- 输入模板用 `--cases file.json`，评分用 `--key file.json`。默认 cases.json 与 key.json，另备 holdout 系列供独立复核。每条 turns 可含用户与助手两句、可选第三项一次性文件正文、fill 次合成进度或 tail 末尾要求。ask 为最终用户问题。评分键依次为类别、严格答案、必需原文、冲突标记、禁用标记，末两项可选。
- 准备轮按固定回复提交。导出正常拟合后的 reviewableText 和在同一份计划上按 4096 窗口经 trimOptional 继续裁剪的版本。offset 从 0 起算。truncated 表示摘录与整条原话不同。估算字节与渲染字节分别记录。extraCalls 仅统计请求中超出一次回复的计划调用。
- 设备端观察者单次新进程和新会话，固定乱序种子 270126，同题各版交错。贪心解码，最多 24 个输出 token，每次 35 秒上限。严格匹配仅去外层空白并统一大小写。NONE 为缺失回答。保留无法作答、超长、拒绝、超时或错误。
- 标记重叠只表示文本同时出现，包括近期实录、历史对照或合法的例外前提。缺项且有任意摘录时会标为可能截断，需核对原话位置。模型精度、输入完整度、越界和真实服务回归分别判断。
