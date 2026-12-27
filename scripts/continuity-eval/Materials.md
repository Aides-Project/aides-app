# 选择本地合成材料的离线复验

从有此工具的工作树运行。只读系统临时目录内已确定是合成样本的单层文件，逐个声明名称和 SHA-256。图片或文件名不是授权。不得指向用户数据、工作区内容或外部目录。以下是输入格式，内容摘要要换成选定合成件的完整十六进制值。

```json
[
  {"id":"p3","file":"sample.pdf","sha256":"...","ask":"What evidence appears on page 3?","range":"3","library":"page 3"},
  {"id":"whole","file":"sample.pdf","sha256":"...","ask":"What evidence appears on page 3?","full":true},
  {"id":"rows","file":"sample.csv","sha256":"...","ask":"Compare these rows.","range":"1,42-44"}
]
```

```sh
driver=scripts/continuity-eval/run.py
python3 -B "$driver" materials --repo "$TREE" --lock "$ROOT/with-aides-lock" \
  --synthetic-dir "$FIXTURES" --cases "$CASES" --out "$OUT/reading.json"
python3 -B "$driver" observe "$OUT/reading.json" --out "$OUT/observer.json"
```

- `TREE` 是带 .git 文件的独立工作树。系统临时目录下用 git archive 导出的副本另加 `--archive-revision` 与完整 SHA。它只标明声明版本，版本核对由复验者完成。运行时测试文件使用排他创建，结束时仅删除本次原 inode 且同内容的文件。不要同时在该包做其他构建。需已有本机缓存，禁用 MLX 构建。
- 基准可附加 `--classic` 使用旧的快速附件选择。PDF 的 `range` 是从 1 开始的页码，长文本是行号。留空则用草稿问题做搜索预览。默认本地文字，`pixels:true` 声明允许附图。默认由配对端提交，`peer:false` 用第一客户端。每题独立服务，不读取之前题目的历史。
- `library` 是该合成件另行通过资料库解析和检索时用的查询。只对 2 MiB 以内的文件运行，返回的候选单独放在 library，不能计为模型收到的内容。另设 `full:true` 才会安装测试包并经导入网关选择整份资料。不可将整份超限当作部分成功。
- 两档输出分别是正常模型与实际 4096 预算再次拟合。text 是应用提供的可审阅请求，evidence、sources、citations、coverage、omitted、images、bytes 与 timing 分开。计时单位毫秒。prepareTotal 包含工具核对材料和可选的独立检索。失败不产生可用于模型评分的输入。结果写入空的新文件，结束后只保留必要汇总。
- 正常档的 dispatched 为真才表示模型网关实际发给本地合成夹具。同一请求的小窗只重新核对派发条件。模拟图片能力可以核对像素与文本的准入和拟合，真实传输仍要求可看图的 MLX 实例。系统语言模型观察仅用文字且为新会话，不给它真值，跳过空输入和带图请求。observe 沿用标识符短答协议，只适合独立的短答题，不能证明其会读图或通读长文。

对 4096 窗口的发送前审阅，使用 `materials --preview-window 4096` 加上相同参数和新的输出文件。该次先按指定接收方准备一套新预览，组装和再次拟合都必须保留本次确认的同一份附件字节。默认不指定时按常规接收方准备。两个窗口都不适合时应选择更少内容。此选项不适用于旧基线。
