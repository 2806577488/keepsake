# brain 同步：能力档案 K + 三级护栏 + 护栏日志（v0.4.57）

对齐 dsh-brain v2.3.6（心智回路 P0.6）。**能力是用户级的**（不随角色卡变）；
本版不做 access/配额/抑制（P1）、即时体验 X（P2），也不碰文游（独立插件）。

## 1. 数据（schema 9 → 10）

```sql
CREATE TABLE user_competence (
  domain TEXT PRIMARY KEY,
  declared TEXT,              -- novice | practitioner | expert | NULL(=auto)
  evidence REAL NOT NULL DEFAULT 0,   -- 派生 E（0..0.75），可随时按衰减重算
  level TEXT,                 -- 合并后的最终档位
  counters_json TEXT NOT NULL DEFAULT '{}',  -- 证据原始计数（App 无 meta 表，附在本行）
  updated_at DATETIME NOT NULL
);

CREATE TABLE guardrail_log (
  id TEXT PRIMARY KEY, session_id TEXT, turn INTEGER, domain TEXT,
  tier TEXT, level TEXT, hard_checks TEXT, action TEXT, at DATETIME NOT NULL
);
-- 索引：guardrail_log_at(at)、guardrail_log_session(session_id, at)
```

迁移 `from<10`：只 `createTable`（幂等，无列迁移）。「清空记忆」全量时连
`user_competence` + `guardrail_log` 一起清；**按角色清空不动**（能力/日志是用户级）。

## 2. 能力档案 K（纯函数 + store，`lib/core/brain/brain_competence.dart`）

- 证据分项（启发式）：产出 `0.30·(1−e^(−n/20))`、确认 `0.25·(1−e^(−c/2))`、
  纠正 `−0.40·min(1,reject)`、术语密度 `0.15·density`（**永远标 heuristic**）、
  回退 `−0.30·min(1,fallback)`、坚持 `min(0.05, 0.05·insist)`；
- `E = clamp(Σ, 0, 0.75)`，再乘 `0.5^(未用天数/180)` 衰减；
- `combineLevel`：**声明是硬覆盖**（声明 novice 不会被证据抬档）；无声明时按证据
  （证据最多到熟手；**专家只能声明**）；`auto` 回证据档；
- 可解释：`CompetenceExplain` 给 declared / E / 逐项分项 / decay / daysIdle / heuristic；
- 证据只接**既有信号**（不新造事件）：用户确认/否定（`observeFactFeedback`）、
  规则抽取产出（`observeTurn` 的 `produce`）、召回被用上（`used>0` 的 `confirm`）；
  `fallback/insist/term` 的 API 已就绪（App 暂无"你忘了/重来"事件源）。

## 3. 三级护栏（硬安全与档位无关）

| 档位 | tier | 行为 |
|---|---|---|
| expert | 跟随 | 直接给结论；末尾一行关键提示 |
| practitioner | 提示 | 给结论，标出不寻常处，等一句确认 |
| novice / 未声明 | 说明 | 给结论并附依据与禁忌，建议复核 |

- **硬安全（命中即提示，与 tier/档位无关）**：剂量上下限（`上限/不超过/≤/以内`、
  `a–b` 取上界、`至少/≥`；g/mg/ml 折算）、配伍红线（「专业规范」里带
  `禁止/忌/不能/禁用/同用/配伍/慎用/不得` 的行）、U 层安全字段（过敏/禁忌/医疗警告/
  紧急联系人）关键词命中；
- 不可逆动作永远 `requiresConfirm`；**不提供"拒绝"档**（`refuseAllowed` 默认 false，
  只有调用方显式给且动作不可逆才为 true）；
- 每次评估写一行 `guardrail_log`（session/turn/domain/tier/level/hardChecks/action/at）。

## 4. 注入（预留预算，紧跟 U 层）

- `能力档位：<domain> 按 <新手|熟手|专家> 对待（<跟随|提示|说明>）`；
- 命中硬安全时：`硬安全（必须提示，不因能力档位跳过）：<具体命中条目>`；
- 两者与 U 层、当前角色行一起**先渲染、先预留预算**，不会被回忆挤掉；
- `settings.brainDebug` 时 `recall-explain` 增加
  `competence: {domain, level, tier, requiresConfirm, hardChecks}`。

## 5. 设置页

「能力档位」卡（设备级）：列出 domain / 最终档位 / E / 分项 / decay / 声明覆盖；
可对任一域声明 `auto / 新手 / 熟手 / 专家`，也可新增域；下方展示最近 5 条护栏评估
（档位 / tier / 直接给还是等确认 / 硬检查摘要）。

## 6. 验收（`test/brain_competence_test.dart`，20 条）

E 公式/边际递减/纠正>确认/术语 heuristic/回退/坚持上限/沉默不计分/cap 0.75/
180 天半衰期/声明覆盖/auto 回证据档/tier 映射；同请求 expert 与 novice 硬检查完全相同、
剂量上下限（含 mg 折算）、配伍红线、U 层过敏、正常请求 follower 不确认而 novice 确认、
不可逆动作任何档位都确认、不提供拒绝档；日志落库可回放、计数持久化、
按角色清空不动能力、全量清空连日志清、schema 10 两表结构（`user_competence` 无 character_id）。

## 7. 0.4.73 更新：按用户消息自动判断能力域

原版聊天入口把 `competenceDomain` 写死为 `general`，因此多声明的域永远不会生效。
0.4.73 起：

- **候选域** = 已建档/已声明的能力域（UI「能力域」新增的域或已有证据的域）；`general` 不参与匹配，只做兜底。
- **匹配**：域名本身 + 内置关键词表（中医/法律/编程/健身/营养/心理/理财/旅行/学业/摄影/音乐/设计等）。
  自定义域按域名字面匹配（支持单字符如 `R`、英文按词边界并容忍复数与 `c++17` 版本后缀）；消息里出现完整域名有额外权重。
- **排序**：命中词长度求和 → 完整域名字面加权；同分先比最长命中词，再按域名字典序（基础域优先于派生域）。
  大小写不同的同域名统一小写并保持顺序无关；`General`/`GENERAL` 也回落到 `general`。
- **逐轮切换**：`BrainService.buildInjection` 根据 `currentInput` 自动选域，注入该域档位/tier，护栏日志记录所选域。
  没有匹配或检测失败回落 `general`；显式传入 `competenceDomain` 仍优先。
- **证据路由**：`observeTurn` 的规则产出、召回 used 确认，以及下一轮 `observeFactFeedback` 的确认/否定，
  都记到对应检测域（不再一律落到 `general`）。`observeTurn` 优先沿用同轮 `buildInjection` 的域（含显式覆盖）；
  反馈沿用上一轮域，按会话隔离，跨会话不串。
- **硬安全不变**：自动命中的专家域仍执行剂量/配伍/过敏硬检查；U 层只有 `safety == 1` 字段参与硬安全（pinned 不再误当硬安全）。
- **UI**：能力弹层说明「每轮按用户消息自动匹配已声明的域，匹配不到用 general」；新增域输入框不再预填 `general`。

测试：`test/brain_domain_routing_test.dart` 11 个 + `test/brain_domain_routing_extra_test.dart` 40 个独立对抗测试。
