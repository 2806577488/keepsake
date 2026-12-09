# 大脑层按 dsh-brain v2.3.1 对齐（0.4.53）

起因：按 `dsh-brain` v2.3.1 的迁移清单反向审计 App 的「自带大脑」，发现 6 条 P0-ish 问题
（虚词被当病人、整句原话当实体要点、focus 无指代也继承、reset 漏表、情绪行仍在注入、
三处双标签）。本次分两个 PR 修掉，不改架构、不加表。

## PR 1：实体层（`brain_entities*.dart`）

对齐 `dsh-brain v2.3.1` 的 `entities.js`：

- **候选名统一白名单**（`isAcceptableName`）：长度 2..12；拦截量词/代词/虚词/通用称呼
  （`一个 一位 这位 那位 一起 这些 那些 不是 没有 什么 …`）；不含常用虚词字；
  首字不是数量/指示字。`这位大姐` / `一个阿姨` / `项目一起做` 不再建号。
- **删除单字兜底**：`病人好多了` 不再建出 `好（患者）`、`我们下一个病人再看` 不再建出 `再（患者）`。
- **敬称后缀要求姓氏开头**：`这位大姐` 不会被抽成 `这位`。
- **不再把整句用户原话写成实体要点**：`ingestMessages` 只 `linkTurn`；事实只来自结构化抽取
  （主诉/处方/复诊…）或手工补。这样「当前对象」不会再退化成最近对话回收站，
  也消掉「原文 + 聊到：」双份注入。
- **匹配与查重去掉窗口**：`listForCharacter` 支持不截断（原来写死 500）；
  `resolveMentions` 过白名单 + ASCII 词边界（`Tom` 不再命中 `Tomcat`）。
- **focus 继承要有指代词**（他/她/它/这位/那位/这个/那个/该患者/该客户/此对象）；
  换对象又没点名时宁可空着。
- **渲染对齐**：要点带类型标签（`- [主诉] 11-26 咳嗽三天`）；空对象整块跳过；
  `person → 人物`；超预算按整行裁，不切半句。

## PR 2：重置 / 注入 / 召回（`brain_store.dart`、`brain_service.dart`、`mood.dart`、`persona.dart`、`chat_controller.dart`）

- **`clearAll` 补表**：清 `entityFacts/entityTurns/entities/brainWmState/characterVersions`，
  并把 `characters.definition*` 清空（**角色卡本身保留**——卡名/用户写的人设是用户资产）。
- **删掉情绪注入行**：`【情绪】当前心情…` 不再进 prompt（mood 只在内部更新；
  对应 dsh-brain v2.3.1 的 §4「不要替用户下累不累的结论」）。
- **三处双标签修掉**：`mood/persona` 的 `describe*` 只返回值，标签只留在注入侧
  （`你的表达倾向：` / `对方的沟通偏好：`）；`当前心情：当前心情：` 等不再出现。
- **实体段计入注入预算**：先渲染实体段并量长度，再算剩余预算；新增 `composeInjection`
  按整行裁剪，保证 `system + 实体段 + 易变注入 ≤ systemInjectMaxChars`。
- **召回只取 user 原文**：assistant 的话不再被当「你以前说过」注入。

## 验证

- `flutter analyze`：11 issues（0 error），改动前 12（少 1 条是顺带清掉的 unused warning），**无新增**。
- `flutter test`：**125 passed**（新增 `test/brain_injection_test.dart` 9 条回归 +
  实体层新增 8 条负例/渲染断言）。
- 两个既有断言因行为变化而更新：`ingestMessages` 不再写整句要点（`facts` 改断言为空）；
  渲染「超预算截断」改成「空对象跳过 / 整行裁剪」。

## 没做（下一个 PR）

1. **无名字场景的对象识别**（用户实际说「这个病人头晕三天」而不是「患者张三」）——
   需要「按症状/主诉建匿名病例」的锚点，见 `dsh-brain` 的 anonymous-case 设计。
2. `facts` 缺对象维度（只有 `characterId`）→ 跨患者串味在 App 侧仍存在，待 v2.3.2 作用域落地。
3. 域角色红线条目化（现在整段自由文本，超预算会被字符截断；`brain_profile_test` 还锁着旧行为）。
4. 信号否定词（`我不累` 仍算累）、好感度只加不减、`energy` 无下限。
5. 开关彻底化：导入/启动整理仍无视 `memoryEnabled` 等开关（`consolidateImportedSessions`）。
