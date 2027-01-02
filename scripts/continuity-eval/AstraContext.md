# 聊天上下文与工具验收

`astra-context.py` 只用本地合成工作区。默认没有运行模式。Swift 主机运行在禁止网络、禁止继承凭据的测试进程内。禁网模拟、取证和另外授权的 API 实测分别记录。没有真实终端、用户命令、设备资料或工作区连接。终端只接受内置模拟器的固定命令。已有的 MLXContinuity.swift 提供两表与双文档的测试类型和观察逻辑，生成的测试不含本地推理，构建设置关闭 MLX。所有提问和子任务均指定同一模型。

## 仅在本地复验

在干净的 aides-app 仓库中执行。需已备妥兼容的 macOS 工具链、组件仓库与同版本 SwiftPM 依赖缓存。使用已有的上级工作区依赖锁，严禁在应用原目录生成测试文件。脚本要求专用的私有临时目录，以及本轮已经登记的固定题面。首次登记只执行一次，不要替换已有文件。

```sh
umask 077
scratch=$(mktemp -d /private/tmp/aides-c6-context27.XXXXXXXX)
mkdir "$scratch/astra" "$scratch/astra-home" "$scratch/astra-tmp"
git archive HEAD | tar -xf - -C "$scratch/astra"
node scripts/continuity-eval/component-mirror.mjs .. "$scratch/mirror"
runner=scripts/continuity-eval/astra-context.py
python3 -I -B "$runner" --scratch "$scratch" --register
python3 -I -B "$runner" --scratch "$scratch" --prepare
python3 -I -B "$runner" --scratch "$scratch" --rehearse
```

镜像从已锁定的本地提交建立，仅含 Tasks 和 Notes。若已有 `.context08-eval/results/code6-astra-27/questions.json`，省略登记步骤，运行器自动对比题目、顺序、模型和费用上限。禁网构建前须在副本中备好锁定的依赖，不能为运行测试而升级依赖。单查某组可追加 `--offline-case history` 等。仅在此命令上补 `--offline-recent` 可单验近期轮压缩、旧轮压缩和分别恢复。单组成功不能代替九组同版本禁网演练。只在排障时加 `--keep-synthetic-wire`，合成请求体仅保留于临时目录，按归属与占用清理。演练中的回复和 token 数均为模拟值。

## 核验方法

- 两个组件的归档、版本和随包静态方法说明均按原件摘要锁定。仅当五道表格题的模型从本题实际菜单选用对应方法时，允许原样提供该说明。其他资料、动态替换和未知版本不在试验范围内。
- history 是五次独立提问，含另建的短聊天。长聊天的八轮固定前史由测试传输离线回填，不送给计费接口生成。每一帧区分实际装入正文、可用目录、模型给出的整理动作、主机是否应用、重开后继续用与读回原件。仅提出、答复声称整理或菜单里有该选项都不算生效。
- direct、retry、joined 共用同一份合成数据，各有独立工作区。第 102 条命中指筛选到深行，和实际翻到下一页分别记录。只把有证据的调用、列、顺序、分支、父行与终端值算入核验。另记作答和预设路径是否一致。
- wait 的模拟器静默约 31 秒，只启动一次。用实际批准、等待参数、是否再次查询、结束码和标记核对，不由模型说法推断等待行为。持续输出和真实系统执行另有独立受控测试。
- ordinary、values、documents、reverse 沿用两表和双文档原题。查找、派发、真实工作者返回、逐字核验、最后主答及双端显示分别判断。诊断用模拟主答不能计入准确率。
- 每组 `run.json` 是测试程序状态，`host.json` 是合成主机白名单证据，`ledger.json` 按调用 UUID 独立核对双侧计量。原四题仅有主机解析后的审计记录，不将其摘要当作实际出站字节摘要。按调用文件查看用量行、模型、计量、请求和回包摘要。账本相符不等于答对。

## 单独授权的真实验收

仅由本轮指定执行人按已确认的模型、费用及合成范围运行。只接受干净的完整提交、同包同测试/镜像/脚本散列、全组禁网演练通过、首次结果目录尚不存在。API 传输只允许直接向 OpenAI Responses 发送已核字节，不转发到其他服务、不跟随重定向、不自动重试、不记录密钥或真实完整请求。实测分支不接受任何回填参数。每次传输前保留独立尝试记录。发生不确定的发出、费用或回包时停止后续付费请求，保留已有结果并人工核对。

按 AidesExecution/AstraTokenRate.swift 中冻结的 OpenAI Standard 费率独立估算，不是实际账单。输入含普通、缓存读取、30 分钟及 12 小时缓存写入，输出已经包含推理用量。正写入未拆分时保留估算区间，预算按高值扣。累计估算到 5 美元即停止下一次外发，已在途请求可能令实际费用略高。这只保护本次试验，不限制产品工具轮数。
