# 弹层多行输入：固定高度 + 内部滚动（v0.4.62）

> 2026-12-10。设置 →「专业规范 / 系统提示词」弹层的输入框在键盘弹起后
> 仍按 `minLines: 6 / maxLines: 10` 长高，文字与说明被挤出弹层。

## 修正

新增 `lib/core/ui/dialog_multiline_field.dart`：

- 固定可视高度：`min(200dp, 屏高 × 0.26)`，下限 120dp；
- `expands: true` / `maxLines: null`，文字在框内滚动，不把父级撑高；
- 圆角 `rCard`（多行字段不是胶囊；全局 `rField` 在 A 皮肤是 999）；
- 内边距 12，顶部对齐。

两个弹层同时改为 `AlertDialog(scrollable: true)`，键盘弹起时标题/说明可滚，
输入框不裁字、不出框。

## 设计库同步

`keepsake-design` v3.15：

- `SPEC.md` §4.6.2「弹层内多行输入」；
- `docs/CHECKLIST.md` G 增加验收；
- `reference/full-settings.html` 新增「弹层 · 专业规范」场景，`reference/full.css` 增加 textarea 样式；
- `CHANGELOG.md` v3.15。

## 测试

`test/dialog_multiline_field_test.dart`：

- 360×640、40 行文本：输入框高度 ≤200 且不抛 overflow；
- 360×480 矮屏：仍不超过上限。
