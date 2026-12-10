# 实体字段抽取：自适应门控（v0.4.58）

> 2026-12-10。把「睡眠期结构化巩固」（主诉/辨证/处方）从严格每 N 轮，
> 改成可选的「按新信息量跳过重复轮次」，默认开。

## 行为

- 设置：设置 → 对话默认 →「实体抽取自适应门控」（`entity_extract_adaptive`，默认开）。
  关闭 = 退回旧行为（严格每 N 轮）。
- 节奏：最短间隔仍为 `entityExtractEveryRounds`（旧 N，默认 3），**不会比旧版更频繁**；
  最长延迟到 `2N` 轮必抽一次（如 N=3 → 最迟 6 轮）。
- 分数：`0.75 * userNovelty + 0.25 * assistantNovelty`，阈值 0.30。
  - 以 user 文本为主：实体抽的是主诉/剂量/复诊，用户说了什么比助手怎么复述更重要；
  - `userText` 少于 8 字（「嗯 / 好的 / 继续」）直接跳过；
  - 新颖度口径与文游共用 `lib/core/text/text_novelty.dart`（去标点字符 bigram 未覆盖率）。
- 不抽时只在 `brainDebug` 打开时 `debugPrint`（不写库、不建事件，避免每轮写盘）。

## 判定顺序

`N<=0`（disabled）→ user 太短（too-short）→ 间隔不足（too-soon）→ 到 2N（max-gap，强抽）
→ 分数达标（novelty）→ 否则 low-novelty。

## 已知边界

- gap 计数在内存（`_entityExtractTicks` / `_entityLastEntityExtractTick`），
  进程重启后从头计；最多让第一次抽取晚 ≤N 轮，不会更频繁。
- 「提到了已知对象」的前置仍在 `runEntityExtraction` 内部：即使门控放行，
  本轮没提到实体也不会调模型（`resolveMentions` 为空直接返回 0）。
- 阈值 0.30 / user 权重 0.75 是起点，需按真实日志校准；目前没有单独的 skipped 事件，
  只在 debug 日志里可见。

## 测试

- `test/entity_extract_gate_test.dart`（8 条）：间隔、短文本、复述、新主诉、
  user 权重、2N 兜底、N=0、配置。
- `test/story_extract_settings_test.dart`：`entity_extract_adaptive` 默认/往返。
- 全量 `flutter test`：见仓库 Actions 或本地输出。
