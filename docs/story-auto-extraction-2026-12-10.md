# 文游：自动抽取候选（叙事态每 N 轮 → 待批准列表）

> 2026-12-10 后续：新增**自适应触发**（按信息新颖度决定要不要抽，默认开启），
> 固定每 N 轮保留为可选策略。设计见 `story-extract-trigger-2026-12-10.md`；
> 下文「每 N 轮」描述的是固定策略的旧行为。

> 2026-12-10。范围：把已就绪的 LLM 抽取模块接进聊天主链路；**只产生候选，不自动改正式数据**。

## 行为

- 开关：设置 → 文游（可选）→「自动抽取候选」下拉（关闭 / 每 3 / 5 / 10 轮；默认 5，`Settings.storyExtractEveryNRounds`，0 = 关闭，范围 0..20）。
- 触发：仅 `storyModeEnabled && 会话处于叙事态 && storyStore.enabled` 时，在**每轮叙事落库后**检查
  `本会话叙事轮数 % N == 0`；未到点不调模型（零请求）。
- 抽取：`story_extractor.dart` 的 `extractStoryVoice`（一次 `completeOnceText`，maxTokens 700，20s 超时），
  输入：本轮 assistant 正文、演员卡称呼、已批准词表、既有 active 信念。
- 失败静默：回调异常/超时/空响应 → 不抛、不影响聊天；只写文游事件 `story-extraction-failed`。
- 候选：一律进 `story.json` 的 `pending` 列表（不参与注入）；去重（同剧情+同角色+内容）并限量 30 条；
  成功写事件 `story-extraction`（added/rejected/error）。
- 审批：文游页「待批准（模型抽取的候选）」→ 批准（信念进 `beliefs` 参与注入；词进已批准 `vocabulary`）/
  丢弃（只删候选）；审批写 `pending-approved` / `pending-rejected` 事件。
- 关闭/非叙事态：**零调用、零读取、零写盘**（服务层先判 `store.enabled`，聊天层先判叙事标记）。

## 边界

- 只读 brain：抽取输入不含 brain 的写路径；候选只进 `wenyou/story.json`，brain 表零改动。
- 不自动改正式信念/词表：未批准候选不进注入（防止模型自己写设定）。
- 抽取失败不重试（调用方约定；失败事件可观测）。

## 测试

- `test/story_extraction_service_test.dart`（13 条）：存储关零副作用、N=0 关闭、未到点不调、跨会话不串、
  到点调一次且候选只进 pending、抛错静默+事件、error 结果落事件、重复去重、批准信念/词、
  丢弃、持久化、清空。
- 全量 `flutter test`：308 passed；`flutter analyze` 11 issues / 0 error。
