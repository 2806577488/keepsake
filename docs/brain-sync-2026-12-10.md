# brain 同步：P0a 置信度/来源 + P0.5 brain 部分（v0.4.56）

对齐 dsh-brain v2.3.4（P0a）与 v2.3.5（P0.5）中**属于大脑**的部分。

> ⚠️ **边界**：文游（角色扮演/叙事）是 App 的**独立可选插件**，使用独立数据、不写入
> 大脑记忆表。因此本版 **不给 brain 表加 narrative/narrativeLevel 列、不做叙事态开关/
> 角标/「包含叙事内容」检索开关**；设置里只放一个默认关闭的「文游模式」占位开关
> （说明文字：文游使用独立数据，不写入大脑记忆；开启后另行配置），本轮不接线任何逻辑。

## 1. 数据（schema 8 → 9）

`memory_facts` 加三列（旧数据默认值即 `conf = 0.5`）：

```
source_kind  TEXT NOT NULL DEFAULT 'consolidated'  -- user_said | inferred | tool_result | consolidated
n_plus       INTEGER NOT NULL DEFAULT 0            -- 用户确认次数
n_minus      INTEGER NOT NULL DEFAULT 0            -- 用户否定/纠正次数
```

新表 **`user_profile`**（U 层：设备级用户档案，跨角色共享）：

```
field PK, value, shareable, safety, pinned, confirmed, source, updated_at
```

- 迁移：`schemaVersion 9`，`onUpgrade from<9` 加列 + `createTable(user_profile)`；
  旧 facts 一律 `consolidated / 0 / 0`（`conf=0.5`，未知）。

## 2. 置信度与来源（P0a）

- `conf = (n_plus + 1) / (n_plus + n_minus + 2)`，**读取时派生、不落库**（3 位小数）；
- 规则抽取 / 手工补写 → `user_said`；LLM 低频补充 → `inferred`；旧数据 → `consolidated`；
- **合并到已有行时保留原来源与确认计数**（不降级、不清零）；
- 注入措辞（只加前缀，不改行格式/预算）：
  - `conf < 0.4` → `（没把握）`；
  - `inferred` → `（推测）`；
  - 两者都命中 → `（没把握，推测）`；
  - 只要本轮真正注入了这类事实，段尾追加 `（不确定的记忆要明说没把握/是猜的。）`。
- 下一轮用户文本的确认/否定（只认句首短句，`对/是的/没错/就是这样/对的`、
  `不对/不是/不是这样/错了/你记错了`；「对不起」「对不对？」不算）：
  对**上一轮真正注入的事实** `n_plus/n_minus ±1`（否定另 `weight −0.05`，下限 0.05）；
  按会话记录待反馈 id，换会话不串，同一条不会被连点；`used/ignored` 召回归因完全不动。
- 调试（设置 → 记忆调试日志）：每轮写一条 `recall-explain`
  `{sessionId, items:[{id,kind,side,score,components,conf,sourceKind}]}`。

## 3. U 层（P0.5 中属于 brain 的部分）

- 白名单字段：`name / language / timezone / allergy / contraindication /
  medical_warning / emergency_contact`（其它字段直接拒绝）；
- 安全字段（过敏/禁忌/医疗警告/紧急联系人）强制 `safety=1, pinned=1, shareable=1`，
  **不提供关闭开关**；注入时**预留预算、必注入**（不参与配额/冷却）；
- 只返回 `shareable=1` 或 safety/pinned 的字段；**自动抽取永远不写 U**——
  只有设置页「设备级用户档案」显式填写（`source=user_declared, confirmed=1`）能写；
- 全量「清空记忆数据」连 U 层一起清（设备级隐私）；按角色清空不动 U。

## 4. 角色隔离（App 已有，本次确认无遗漏）

- 事实 / 情节 / 原文召回 / 实体 / 焦点槽位全部按 `characterId` 过滤；
- 注入常驻一行：`当前角色：<角色名>`（角色名缺省回落角色 id）。

## 5. 验收（`test/brain_sync_test.dart`，24 条）

- conf 公式/来源归一/措辞三档/确认否定识别；合并保来源与计数；
- confirmFact 正负与 weight 下限；注入前缀 + 元认知句 + explain 明细；
- 上一轮注入事实的确认/否定（按会话隔离、不连点）；
- U 白名单拒绝、安全字段强制、只注入 shareable/safety、极小预算仍注入安全字段、
  自动抽取不写 U、清空语义；
- 当前角色行；事实/原文按角色隔离；
- schema 9 新列可读写且旧行默认；**brain 表无 narrative 列**、文游开关默认关且不进 brain 配置。
