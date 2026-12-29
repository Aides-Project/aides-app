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
- lookupLimit 是查找规划上限。三档均为 31,744。普通主答另有 replyLimit。sentCost 是主机估算，字节数只表示序列化大小。两者都不能作为提供商实测词元或解读为远端压缩。测试没有检查服务内部缓存和计费。
- 单独检查模拟订阅用量、未完成、切换和工具选材，可运行下列命令。

```sh
AIDES_ENABLE_MLX=0 GIT_ALLOW_PROTOCOL=file /Users/yijiang/Desktop/aides/with-aides-lock \
  swift test --disable-automatic-resolution -j 2 --no-parallel \
  --filter 'SubscriptionBudgetTests|SubscriptionProfileSwitchTests|WorkspaceLookupCloudTests'
```
