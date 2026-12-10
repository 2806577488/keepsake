# 文游：自适应抽取触发（信息新颖度 → 决定要不要抽）

> 2026-12-10。把「每 N 轮固定抽一次」改成可选的「按自上次抽取以来的新增信息量触发」。
> 纯确定性计算，不额外调用模型；候选仍然只进「待批准」，批准前不参与注入。

## 1. 为什么不是「信息熵」

模型 token 熵（logprobs）当前 backend 不提供，且它衡量「模型对下一个 token 多不确定」，
不是「这一轮有没有值得整理的自我表达」：打斗/场景描写熵很高，但几乎没有信念与私人用词；
一句平静的「这块石头我给它起个名字」熵很低，却正好是 anchor + 新词。

因此触发信号改为**自上次抽取以来的新增信息量**（覆盖率口径）：

- `novelty`：本轮去标点字符 bigram 相对「已批准词表 ∪ 既有信念 ∪ 更早回复 ∪
  本轮之前的待抽轮次」的未覆盖率（0..1）；
- `repetition`：与更早回复的最大 5-gram 重叠（复用 `selfQuoteOverlap`，0..1）；
- `score = 0.7 * novelty + 0.3 * (1 - repetition)`。

## 2. 门槛（`story_extract_trigger.dart`）

| 门槛 | 默认 | 作用 |
|---|---|---|
| `pendingSoftLimit` | 20 | 待批准积压到 20 条就停抽（再抽也是堆着） |
| `minGap` | 2 | 两次抽取至少隔 2 轮 |
| `maxGap` | 5（= 设置里的 N） | 兜底：隔到 N 轮必抽一次，长静场不丢锚点 |
| `minChars` | 60 | 本轮太短不抽（一句话都凑不齐，抽不出 anchor/词） |
| `threshold` | 0.35 | 分数达到才抽 |
| `batchMaxTurns` | 3 | 一次最多合并几轮 |
| `batchMaxChars` | 4000 | 合并材料字数上限（与抽取模块一致） |

判定顺序：空材料 → 积压 → 间隔 → 长度 → 到 maxGap 强抽 → 分数达标 → 否则不抽。
原因串稳定：`no-material` / `pending-full` / `too-soon` / `too-short` / `max-gap` /
`novelty` / `low-novelty`。

## 3. 批量材料（顺手修掉「只抽最后一轮」）

原实现只把**最后一轮** assistant 回复送给模型，触发点前后被跳过的轮次永久丢失。
自适应触发改为：触发时把「自上次抽取以来」的几轮一起送，按每轮相对其之前内容的新颖度
取分数最高的 ≤3 轮，保持时间顺序、总字数 ≤4000，用 `\n\n` 连接。
抽取提示词相应改为「她的回复（可能合并了自上次抽取以来的几轮）」，并增加一条
「同一说法以最近一轮为准，复述前文不要重复抽」。

## 4. 接线

- 设置：`story_extract_policy` = `adaptive`（默认）/ `fixed`；`story_extract_every_rounds`
  在 `fixed` 下是间隔，在 `adaptive` 下是**最长兜底间隔**（0 = 关闭）。
- 设置页「自动抽取候选」下拉：关闭 / 固定 · 每 3/5/10 轮 / 自适应 · 最长 3/5/10 轮。
- 聊天侧 `_storyMaybeExtract` 从当前分支取最近回复，`StoryStore.turnsSinceLastExtraction`
  以最后一次 `story-extraction` / `story-extraction-failed` 事件为界恢复被跳过的轮次。
- 事件：成功仍是 `story-extraction`（payload 增加 `policy` / `reason` / `score` / `turns`）；
  失败 `story-extraction-failed`；打开 `brainDebug` 时额外写 `story-extraction-skipped`
  （带 reason/score/novelty/repetition/gap/pending），用于校准阈值。

## 5. 成本与预期

- 固定每 5 轮 ≈ 0.2 次/轮；自适应在会话早期新颖度高时更密（约 2–3 轮一次），
  后期重复变多时自动变稀，由 `maxGap` 保证上限；
- 待批准积压时完全停抽，避免「不审批还一直烧模型」；
- 阈值 0.35 / minGap 2 只是起点，应拿 `story-extraction-skipped` 的真实分布校准。

## 6. 测试

- `test/story_extract_trigger_test.dart`：bigram 归一化、新颖率、四种门槛、最长兜底、
  批量选择（顺序/上限/字数）、配置与策略解析。
- `test/story_extraction_service_test.dart`：原 13 条固定策略用例 + 自适应
  （间隔不足、低新颖度、强抽、材料合并、清零）。
- `test/story_extract_settings_test.dart`：策略 JSON 往返、旧数据/未知值回退、轮数范围。

## 7. 与其它「自动抽取」的关系

App 里不止文游一处后台抽取。当前的 3 个模型调用点：

| 抽取 | 触发 | 现状 |
|---|---|---|
| 文游 信念/词汇 | `story_extract_policy`（本次） | 固定 N / 自适应 |
| 实体字段（主诉/辨证/处方） | `entityExtractEveryRounds`（默认 3）+ `entityExtractAdaptive` 门控 | 固定轮数或自适应（v0.4.58，见 `entity-extract-gate-2026-12-10.md`）；已有「提到实体」前置 |
| 角色定义 bootstrap/修订 | 证据计数 `definitionEvidence >= 6` | 按证据量，不是轮数 |
| 情节摘要 episode | `consolidateEveryTurns`（默认 6） | **本地规则** `summarizeEpisode`，不调模型 |

`story_extract_trigger.dart` 的 `textNovelty` / `chooseStoryExtractionMaterial` 是域无关的
（只吃文本和已知词/信念），可以复用给实体字段抽取；但两者的「值得抽」信号不同：
实体更看**用户说了什么**（主诉/处方），文游看**角色自己怎么说**。所以不要共用一个阈值，
下一步若接入实体抽取，应单独配置阈值并用 `story-extraction-skipped` 同款事件观测。

## 8. 明确没做

- 不用 embedding / 不调第二次模型来判断「值不值得抽」：本地无向量模型，
  且多一次调用正好抵消省下来的成本；
- 不把熵阈值做成用户可调滑块（先用常量 + 事件日志校准，避免设置页继续膨胀）；
- 不自动回填历史会话（只从启用后的叙事轮开始）。
