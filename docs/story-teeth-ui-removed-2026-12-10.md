# 移除用户可见的「小齿评测」入口（v0.4.63）

> 2026-12-10。用户反馈：内置夹具评测对用户没有意义，而且 4/5 的 ✗ 会让人误以为
> 「小齿不合格」。

## 它是什么

`story_voice_fixture.dart` 是移植时用的**校准夹具**：5 个固定情景 × 每个 3 条候选首句，
拿内置判定器（`judgeVoiceLine`）跑一遍，与人工 `expect` 比对。它测的是判定器与夹具的
一致性，不是用户的角色/剧情。15/15 判定一致才是有效指标。

第 5 个情景「卡住的齿轮」是**反面情景**（期望 0 条 alive），旧 UI 的通过条件却是
「每情景 ≥2 条 alive」，所以它永远显示 ✗、整体永远 4/5——旧 UI 口径本身是矛盾的。

## 改动

- 设置页 `StorySettingsTile` 删除「跑小齿评测」行；
- 文游页 `StoryScreen` 删除「小齿评测」分区；删除 `showWenyouTeethDialog` /
  `_TeethScenarioRow`；
- `story_voice_fixture.dart` 保留，只给 `test/story_voice_test.dart` 做回归
  （15/15 判定一致、逐条期望对比）；
- `story_ui_test.dart` 改为断言设置页不再出现该入口。

## 设计库

设计库没有这个入口的正式规格（只在工程文档里出现过），无需改 SPEC；本文件记录
「移除」这一决定，避免以后又加回用户界面。

## 测试

- `test/story_ui_test.dart`：设置页无「小齿评测」；
- `test/story_voice_test.dart`：夹具 5×3 判定与期望一致（回归保留）。
