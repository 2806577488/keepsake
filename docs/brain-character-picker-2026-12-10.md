# 大脑分层：3000+ 角色卡不再卡死（v0.4.64）

> 2026-12-10。导入 3000+ 会话后，「大脑分层」把所有角色卡渲染成
> `Wrap<ChoiceChip>`，打开页面卡死且无法查找。

## 问题

- `brain_layers_screen.dart` 的 `_loadCards()` 取全部角色卡后，直接把每张卡
  塞进 `Wrap` 的 `ChoiceChip`；3000 张 = 3000 个 chip 同时布局。
- 没有搜索/筛选；名字大量是「角色 N / 未命名角色 N」，肉眼找不到。

## 修正

- 顶部只保留**当前角色一行**（头像 + 名字 + 「共 N 张角色卡 · 点击切换」），
  只在 >1 张卡时显示；点击打开 `showCharacterPicker`。
- 新增 `features/settings/character_picker_sheet.dart`：
  - 85% 高底部弹层，顶部搜索（按名字、大小写不敏感）、右侧「显示 N」；
  - `ListView.builder` 虚拟化，只构建可见行；
  - 当前卡 `check` 标记；空结果「没有匹配的角色卡」；
  - `displayNameOf()` 统一空名回落「未命名角色」。
- 角色数据仍一次读取（3000 行量级很小），但**不再构建 3000 个 widget**；
  搜索是内存过滤，逐键即时。

## 设计库

`keepsake-design` v3.16：`docs/brain-layers.md` §2.1 角色选择弹层规格、
CHECKLIST §32 两条验收、CHANGELOG。

## 测试

`test/character_picker_test.dart`：

- 3000 张卡：`ListTile` 同时存在数 < 50（虚拟化）；
- 搜索「角色 2999」→ 只显示 1 行；
- 点一行返回选中的 `CharacterRow`。
