# 复核普通云端聊天实际送出的历史

在独立包根目录运行。仅用自行构造的合成对话，问题、历史和模拟答复都不能使用用户数据。测试用本地模拟的订阅目录、授权和响应事件，不接触已登录的服务，不启动生产主机。末问经过当前主机、预算、模型网关及实际的订阅请求编码。测试不请求模型，不检验答题正确性。

输入是 JSON 数组。每组有唯一的字符串或整数 id，turns 为若干对用户和助手原文，ask 是本轮新问题。peer 为可选布尔值。不要提供正确答案或评分键。示例

```json
[
  {"id":"initial","turns":[["展厅墙面选浅蓝。","明白了。"],["改用橙色，窗框不变。","明白了。"]],"ask":"最后确认了哪种墙面颜色？","peer":true}
]
```

在独立工作树使用已缓存依赖。指定的目录需存在，输出文件不可预先创建。用 `git archive` 创建的临时包应在系统临时目录中，另传 `--archive-revision` 和完整的源提交号。

```sh
python3 -B scripts/continuity-eval/subscription-history.py \
  --repo "$PWD" --lock /Users/yijiang/Desktop/aides/with-aides-lock \
  --cases "$D/cases.json" --out "$D/stages.jsonl"
```

默认测试 32768、65536、131072 三档。可重复传入 `--window` 指定子集。默认输出脱敏位置及计量。明确加 `--capture-input` 后才保留送到本地接收端的合成角色原文。脚本只新建权限为 0600 的报告，入口和输出都应放在私有目录中。报告的 replayRevision 表示工作树 HEAD 或归档声明的提交号。casesSHA256 是整份输入数组按紧凑 JSON 编码后的摘要。

## 判读要点

- 保持问题和历史不变，只改目录上限。再把同一句决定在早期和近期的位置互换，其余轮次顺序不动，区分入选前丢失和容量裁剪。若要做相反决定的对照，除该轮文字外，保持其他输入不变。
- 位置从最早的用户消息算 0，助手为 1，下一对从 2 开始。实际输入中有当前问题。历史为空未必表示没有历史。先看有无符合资格的历史、已取候选和拟合前后的差异，再对照真正送到测试接收端的消息。
- lookupLimit 是查找规划可用输入量。订阅窗口经确认后，规划和主答分别按同一有效窗口扣除各自的输出与协议预留。只有原 32K 档的 lookupLimit 仍为 31,744。普通主答另有 replyLimit。sentCost 是主机估算，字节数只表示序列化大小。两者都不能作为提供商实测词元或解读为远端压缩。测试没有检查服务内部缓存和计费。
- 单独检查模拟订阅用量、未完成、切换和工具选材，可运行下列命令。

```sh
AIDES_ENABLE_MLX=0 GIT_ALLOW_PROTOCOL=file /Users/yijiang/Desktop/aides/with-aides-lock \
  swift test --disable-automatic-resolution -j 2 --no-parallel \
  --filter 'SubscriptionBudgetTests|SubscriptionProfileSwitchTests|WorkspaceLookupCloudTests'
```

## 区分预检与本次实际指令

测试在 DEBUG 下给这一个模拟网关装入只读观察器。它在发出前完成权限复验后接收正文结构，不接触令牌、请求头或回答。本组模拟订阅请求的近期区先取最近六对。`eligible` 是聊天可见正文的位置索引。`recent`、`prepared`、`fitted`、`sent` 分别给出近期、准备、拟合和实收位置。`earlier` 记录更早的消息，`lookupAuthorized` 和 `lookupNeeded` 记录本轮查找授权与规划决定。`messageOnly` 和 `excludedHistory` 表示本次请求的范围，`gap` 记录前文中断。

- executionWireMatches 要求接收端实际消息的每一个角色、每段历史、参考资料顺序、当前问题及指令均与本次执行计划逐字节匹配。contentCount、questionBytesMatch、orderedReferenceBytesMatch 分别核对内容块、原问题和参考资料。
- rawInstructionsMatch 单列另一次预检与本次收到的原指令是否一样。两次都由主机签发单一展示头时，另报 singleIssuedHeaderEach、distinctIssuedNonces 和 instructionsMatchExceptIssuedNonce。仅在各自头与各自计划签发的标识完全一致时，才把两份预检和执行指令里的该段标识等长替换后比较。此对照不放宽本次执行与接收器的原文一致性。用户消息或引用里的类似字样不会作为主机头。可选输入报告对该标识作等长占位。
- 可以给原命令多次追加 `--review-position 0 sable --review-position 1 sable`，模拟明确选中第 0 条和第 1 条。每个号码必须属于所有样例。使用配对设备的页面搜索查给定检索词，必须在返回页中找到同一聊天、同一消息、可外发的签名条目，最多 8 条。搜索不到、禁用、选错或授权失效的条目均不能由位置直接取正文。selectedPositions 记录所选位置，selectedReferences 记录装配为引用且经接收端验证的位置。此选项不勾选额外检索，不扩大自动重放。

## 对照同一对话中较早的决定

用同一份自拟合成输入分别运行两次，使用不同输出文件。第一遍不加开关，第二遍增加 `--allow-lookups`，模拟这一次明确允许额外查找。不能同时使用 `--review-position`。测试主机仅有当前对话，发送端仅为进程内模拟接收器。出现额外规划调用、未完成或最终请求对不上执行计划均会报错。

比较 `earlier` 与 `recent`、`prepared`、`fitted`、`sent`，并核 `executionWireMatches`。允许查找不表示模型已经查找。原文由聊天内仍可见的问答与生效更正决定。旧调用凭据、旧的受限标记、单独保存或忘记记忆都不会剔除同聊中仍可见的原问答。

有实际投递历史且启用复核时，`rechecks` 每项为真表示对应断言通过。移除当前调用设备或所用原问应让先前计划失效。改变跨聊天自动记忆的暂停状态或版本、改动历史调用的标记或凭据，不应让本聊天原问答消失。另看 `changedOnRestore`、`invalidAfterSave` 与 `validAfterForget` 对应的实际位置。此处只验证模拟传输，不调用真实订阅。
