# 事实作用域（v0.4.55 / 对齐 dsh-brain v2.3.2）

## 为什么

v0.4.54 之前 `memory_facts` 只有 `side`（user / self）两维，**没有"这条事实讲的是谁/哪场对话"**：

- 所有会话的事实混在一个池子里：问"李四的降压药"，`患者张三青霉素过敏` 一样进候选；
- 实体层（`entity_facts`）能存"关于张三的要点"，但**事实注入仍走全局池**；
- App 还有"多角色"（`characterId`）这一维，基线里根本没有对应位置。

结论：**隔离不能靠检索层再过滤，必须写进写入时的数据里**。

## 数据（schema 8）

`memory_facts` 加三列（旧的 `character_id` 维度保留）：

```
scope_kind     TEXT NOT NULL DEFAULT 'global'   -- global | session | entity | character
scope_id       TEXT NOT NULL DEFAULT ''         -- 会话 id / 实体 id / characterId；global 为空
source_session TEXT                            -- 写入时的来源会话（只做溯源，不参与可见性）
CREATE INDEX memory_facts_scope_kind ON (side, scope_kind, scope_id)
```

迁移：`schemaVersion 7 → 8`，`onUpgrade from<8` 里 `_tryAddColumn`（加列即带默认值）。
旧事实统一 `global`（没有来源可回溯，跨会话仍可见，行为不比之前差；已知取舍）。

## 写入归因（`BrainStore.mergeFacts`）

| 事实类型 | 作用域 |
|---|---|
| `profile` / `preference` / `style` / `promise` / `project` / `relation` / `habit` / `memory` | `global` |
| `event` / `other` | `session`（= 来源轮次的 sessionId） |
| 候选自带 `scopeKind/scopeId`（手工 / 未来 LLM 补充） | 按它写 |
| 没有 sessionId | 一律 `global`（宁可全局可见，也不静默丢事实） |

- 合并只在**同一 `(scopeKind, scopeId)`** 内发生：同一句话在"某会话"和"某对象"下各存一条，
  不会被相似度合并掉。
- 手工写入：`BrainStore.upsertFact({side, text, kind, scopeKind, scopeId, sourceSession})`，默认 `global`。

## 读取过滤（`BrainStore.factsForPrompt`，fail-closed）

```
可见 ⇔ scope_kind == 'global'
     ∨ (scope_kind == 'session'   ∧ scope_id == 当前会话 id)
     ∨ (scope_kind == 'character' ∧ scope_id == 当前 characterId)
     ∨ (scope_kind == 'entity'    ∧ scope_id ∈ 本轮【当前对象】实体 id)
```

- **拿不到会话 → 只注入 global**（不是"注入全部"）。
- `entity` 的可见性只看本轮解析出的当前对象（`chat_controller` 把 `resolveForTurn` 的焦点实体 id 透传给
  `buildInjection(entityIds:)`），不是全库实体。
- `BrainConfig.factScopeFilter`（默认 `true`）：`false` 退回 v2.3.1 的"全池"行为，排障/滚动升级用。

## 开关门控（审计 §5/§8）

- `consolidateImportedSessions(memoryEnabled, moodEnabled, personaEnabled)`：
  关闭的层**一条都不写**（facts / episodes / mood / persona）；三层全关直接返回 0。
- 导入完成（`import_tile`）与启动补整理（`sessions_screen`）都先读设置；三层全关不发整理任务。
- 请求侧：三层全关时**不建默认角色卡、不写 `sessions.character_id`**；
  已有角色卡的人设/「我是谁」仍只读注入（只读已绑定卡，不创建）。

## 验收

- [x] 会话 A 说"我明天要面试" → `scope_kind=session, scope_id=A`；会话 B 看不到
- [x] 会话 A 说"我喜欢吃辣" → `global`；会话 B / 无会话都能看到
- [x] 拿不到会话 id → 只返回 global（fail-closed）
- [x] 同一句"张三青霉素过敏"分别写 `session:A` / `entity:张三` → 两条，不合并
- [x] 只有【当前对象】是张三时，`entity:张三` 的事实才进注入
- [x] `character:c1` 只在当前角色命中时可见
- [x] 旧库升级：原事实一条不少，`scope_kind` 全为 `global`
- [x] 关掉 `factScopeFilter` → 回到全池；打开恢复
- [x] 三层全关后导入不写 facts/episodes/mood/persona

回归用例：`test/brain_facts_scope_test.dart`；配置：`Settings.factScopeFilter`
（`setFactScopeFilter`，持久化键 `fact_scope_filter`，默认 true）。
