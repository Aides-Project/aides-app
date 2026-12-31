# 从 Home 发起一次只读研究

[原人工转入合约](HomeDelegation.md)继续独立运行。新入口位于 Home 页头，要求支持研究协议的主机、启用 Home 以及可用的 ChatGPT 订阅。其他云接收方式尚未验证。用户选择实际型号，程序不猜哪个型号是旗舰。开启研究不改变聊天默认模型或本地 Home 的问答路线。

## 用户能检查什么

1. 在 Home 普通输入区留一条未发送草稿，打开「新建后台研究」。研究问题应为空。选择已有普通聊天和订阅模型。仅输入虚构数据，例如“甲方案耗时 9 天，乙方案耗时 6 天，窗口 7 天。比较两个方案的余量。”
2. 检查问题原文、保存位置、实际订阅和型号、连接与上下文版本。普通研究不会自动带入聊天历史、偏好、记忆或附件。主机只附加固定只读规则。返回修改后须重新审阅。未经确认不建立任务。
3. 发送前请确认保存位置。有权查看该聊天的配对设备都能看到问题和报告，也可以从原任务取消未完成的请求。只有提交设备能在 Home 跟踪和取消这项研究。关闭面板后可重开看进度、读报告和跳转原任务。取消不能收回已发送的内容。
4. 核对后、确认前关闭 Home 会废止核对。受理后关闭 Home 只隐藏跟踪，普通聊天仍能查任务、取消任务和阅读报告。真实设备撤权、来源失效和连接版本变化仍会阻止不合规派发或保存。
5. 默认只发送本次填写的问题。若要对照两条已经发过的消息，需单独选择并核对两条原文。固定指令要求缺少材料时先指出缺口。报告仅表明收到了模型答复，不证明模型查阅过外部材料、完成了真实研究或执行了操作。
6. 研究沿用主机的普通任务队列。主机记录该研究的云端主答已经派发后，在等待回复期间可以接手另一聊天的一个普通请求。准备问题、本地复审、同一聊天、第二项研究和两个普通请求仍保留原队列的限制。没有单独启动服务。真实提供商仍可能限制并发。
7. 研究不浏览网页、不读文件、不操作工具，也不接受中途附加材料。题目只能由用户在独立编辑区填写。用户仍须核对自己输入的内容。

## 单独比较两条消息

1. 在后台研究里选择「比较两条消息…」。从保存报告的聊天之外搜索两条不同的用户消息。两条原文可分别来自同一工作区中仍保持配对的两台设备，均须通过同一订阅账号交给同一模型并收到答复。仅本机、私密或已撤回的原文不可用。每条最多 4096 个 UTF-8 字节，超长时不取节选。换设备后请重新搜索、选择和确认，不能沿用另一台设备的搜索结果或确认凭据。
2. 核对问题、接收方、保存位置、两条原文和顺序，再点「发送并比较」。发送内容为固定规则、按核对顺序编号的两条原文和本次问题。引用标签采用 S1、S2，聊天标题、设备和消息标识不附加到引用。报告可能复述材料，请先核对谁能查看保存位置。
3. 更换聊天或模型后须重选。材料失效时请重新核对两份来源。旧主机不支持比较时不能退回只发送问题。

## 离线复验

在隔离工作树包根运行。仅使用合成主机、假订阅目录和内存接收器。测试不会登录供应商，不要在真实工作区发送示例。

```sh
AIDES_ENABLE_MLX=0 /Users/yijiang/Desktop/aides/with-aides-lock swift test -j 2 --no-parallel --filter 'HomeDelegation|HomeResearch'
```

- [主机和接收端](../../Tests/AidesServerTests/HomeResearchReceiverTests.swift)向实际配对路由发送请求。核对预览零派发、同名设备与同名目的地、错版拒绝、确认并发、重启幂等、任务接收、取消及迟答。接收器在序列化后检查正文。普通研究只发送固定指令和一条用户问题。用 `eitherPairedDeviceCanReviewAndSendBothDeliveredOriginals` 对调比较的发起设备，核对两条原文的顺序、内容及回执归属。返回内容来自测试，不代表真实模型质量。
- [两份原文与确认](../../Tests/AidesServerTests/HomeResearchComparisonTests.swift)逐字核对订阅请求，并检查跨端、原文变动、撤权后恢复和重启。另可用 `AIDES_HOME_COMPARISON_PREVIOUS_HOST` 指向支持单题研究但还不支持两条原文比较的旧主机，独立检查降级拒绝。
- [执行限制](../../Tests/AidesServerTests/HomeResearchGateTests.swift)检查项目已授权情况下的工具拦截、提示篡改和二次派发。[持久化](../../Tests/AidesServerTests/HomeResearchStorageTests.swift)检查旧授权格式、原问题不可用和时限。可选环境变量 `AIDES_HOME_RESEARCH_PREVIOUS_HOST` 指向可信的旧版 AidesServer 可执行文件。只读探针仅调用 `workspace-identity inspect`，要求它能读受理前的临时库并拒绝受理后的新版授权。请始终用支持新授权版本的主机重新打开含研究任务的工作区。
- [调度对照](../../Tests/AidesServerTests/HomeResearchReceiverTests.swift)使用主机自己的执行器和模拟订阅接收器。筛选 `HomeResearchReceiverTests/foregroundFinishesBeforeResearchReleaseOrCancellation` 和 `HomeResearchReceiverTests/sameSubscriptionServesPairedChatWhileResearchIsInFlight`。主机须在保持研究传输未返回的期间，记录另一聊天主答的派发、收到完整答复并让配对端读到该答复。日志记录实际派发时间和取消至传输停止的时间。旧版串行对照是本分支的 `62db34397`，对应 `HomeResearchReceiverTests/foregroundMainReplyWaitsForReleaseOrTransportCancellation`。两个版本均不接触外部服务。
- [客户端](../../Tests/AidesDesktopTests/HomeResearchClientTests.swift)检查手稿和受理回执、迟到响应、断线和设备切换。另以 `AIDES_HOME_RESEARCH_EVIDENCE` 指定全新绝对目录，并仅运行 `--filter HomeResearchScreensTests`，在进程内挂载原生视图，检查大字窄窗、双语、任务详情和跳转。

## 验收边界

助手文字、普通 Home 提问和旧答都不能代替批准。预览只保留同设备最后一份的短时摘要，五分钟或进程结束即失效。确认、普通聊天受理和只读授权在同一主机事务中校验。之后重试只查原回执。任务受理后沿用原账本和调用记录，查进度无需读取报告正文。报告展开时核对同任务、同次请求、同一模型调用与已保存的原答。传输开始后如主机中断，不自动重派。设置中原有的本地复审仍可否决。

[回执与失败投影](../../Tests/AidesServerTests/HomeResearchStatusTests.swift)对照主机、两端快照、增量和重启。原生拒答、带文字的混合拒答、长度截止和只有工具调用的返回不会保存报告。若主机已记录派发却没有完成回执，查看原任务只会重新核对现有记录，不会重新请求服务商，也不会重发问题。模型在普通文字中表达拒绝或给出错误内容，不能靠传输协议识别，仍需用户核对。
