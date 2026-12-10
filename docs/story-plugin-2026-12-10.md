# 文游插件（App 侧，2026-12-10）

> 状态：**MVP 已落地**（独立可选插件，默认关）。本文件只描述本次新增的东西；
> 上游规格见 `story-work/wenyou/DESIGN-wenyou-plugin.md`（文游不属于 dsh-brain 基线，
> 也不混进同步到 App 的 brain 系统）。

## 1. 定位与边界

文游负责「**角色怎么说、信什么**」（叙事 / 信念 / 词汇 / 声音），不负责「记得什么」：

| 能力 | brain（既有系统） | 文游插件（本次实现） |
|---|---|---|
| 记忆：事实 / 情节 / 原文 / 情绪 / 人格 | ✅ 拥有 | **只读**（窄接口） |
| 剧情 / 叙事态 / 演员卡 | ❌ | ✅ 拥有 |
| 信念 B（"她以为"，可错，带 confidence + anchor） | ❌ | ✅ 拥有（独立存储） |
| 词汇 V（角色自己的说法，可批准） | ❌ | ✅ 拥有（独立存储） |
| felt / 观测事件 | ❌ | ✅ 拥有（独立存储） |
| 声音检查（含小齿判定） | ❌ | ✅ 确定性检查（不调模型） |

硬边界（逐条满足）：

1. **默认关闭**：`Settings.storyModeEnabled` 默认 `false`；关闭时**零副作用**——
   不解析数据目录、不建文件、不读 brain、不注册任何注入段、不调模型。
2. **独立存储**：`<应用支持目录>/wenyou/story.json`（JSON 文件，**不用 brain 的 drift 库**）。
   App 的 brain 数据库是 `<应用支持目录>/keepsake.sqlite`，两者不共享连接、不共享表。
3. **只读 brain、永不回写**：只通过 `StoryBrainPort` 读（`BrainStore` 的公开读方法：
   `recallCandidates` / `factsForPrompt` / `recentEpisodes` / `mood` / `personaTraits`）；
   端口**没有写方法**，实现里没有任何 INSERT/UPDATE/DELETE。
4. **不冒充事实**：文游数据不进入 brain 的事实/情绪/人格表；信念置信度是「角色自己多确信」，
   与 brain 的事实置信度是两套，不互相赋值。
5. **不同步**：`wenyou/story.json` 的 schema/表名与 brain 无关；brain 的数据同步/备份清单
   不包含它（本文件与存储文件里没有任何 brain 表名，单测有断言）。

## 2. 文件清单（全部为新增文件，未改任何既有文件）

```
lib/core/story/story_voice.dart            # voice.js 的纯 Dart 移植（纯函数，零 IO）
lib/core/story/story_voice_fixture.dart    # 内置小齿夹具（5 情境 × 3 候选首句，逐字同上游）
lib/core/story/story_store.dart            # 独立 JSON 存储 + Riverpod provider（开关随 Settings 重建）
lib/core/story/story_brain_port.dart       # 只读 brain 窄接口（BrainStore 实现）
lib/features/story/story_screen.dart       # 文游主页面（剧情/演员卡/信念/词汇/声音检查）
lib/features/story/story_settings_tile.dart# 设置页「文游（可选）」一行：开关 + 打开 + 跑评测
test/story_voice_test.dart                 # 23 条：校验 / supersede 链 / 4 类观测 / 小齿 5×3
test/story_store_test.dart                 # 10 条：CRUD / 关闭零副作用 / 不碰 brain / 只读端口
test/story_ui_test.dart                    # 2 条 widget 冒烟：开关 + 跑出 pass rate
docs/story-plugin-2026-12-10.md            # 本文件
```

设置页的插入位置由设置页批次负责：分区标题 `文游（可选）` 内放
`const StorySettingsTile()` 即可（旧的占位 Switch 由该批次替换）。

## 3. 功能

### 3.1 剧情 / 演员卡（隔离域）

- 一段「剧情」= 一个叙事工作区（标题 + 场景自由文本），可建多个、选当前故事、改场景、删除。
- 一个剧情绑定**一张普通角色卡**（`characterId`）作为演员；同一张卡在多个剧情共享自己的
  信念/词汇，不同卡之间**互不可见**（隔离域与 brain 的 `character_id` 分区一致）。
- 演员卡只读：页面只展示「已绑定 characterId / 角色名」，从不改 brain 的角色卡。

### 3.2 信念 B

- 校验（`createBelief`）：`characterId` / `statement` / `anchor` 必填，`confidence ∈ [0,1]`，
  statement ≤ 2000 字、anchor ≤ 120 字；非法候选不落库，只记 `belief-rejected` 观测事件。
- 修正：插新行 + 旧行 `supersededBy = 新 id`；**旧行永不删**，链可用 `beliefChain` 考古。
- 注入选择（`chooseBeliefs`）：已修正旧行不参与；同话题 +3、同 anchor +3、query 提到 anchor +2，
  再按 confidence / 时间排序取 top-k（默认 3）。

### 3.3 词汇 V

- 只收关键概念（2–24 个码点、去引号/空白、禁换行）；按角色卡隔离。
- `model_proposed` 默认**未批准**，必须在 UI 点「批准」后才可注入；其它来源默认已批准。
- 注入子集（`vocabularySubset`）：只带当前这些信念用到的词、去重、≤8 个。

### 3.4 声音检查（确定性，4 类观测 × 一份草稿）

| # | 观测 | 计算 |
|---|---|---|
| ① | 词表外术语 `voice-out-of-vocab` | `validateVoice(草稿, 已批准词表, keyTerms=公共术语表)` |
| ② | 自引重叠 `voice-self-quote` | `selfQuoteOverlap(草稿, 本次会话此前草稿, n=5)`，阈值 0.6 |
| ③ | 比喻保留 `episode-metaphor-flattened` | `metaphorPreserved(只读 brain 最近一条用户原文 → 草稿, 私人词表)` |
| ④ | 小齿判定 | `judgeVoiceLine(草稿, 场景)` → `dead` / `fake_alive` / `alive` + 原因 |

- 只观测不拦截（不硬改文本）；命中 ①/② 时写文游自己的 `wy_events`，不写 brain。
- 不调模型、不发网络请求。

### 3.5 小齿评测夹具（v0.4.63 起只做回归测试）

- 内置夹具与上游 `docs/wenyou/voice-cases.json` **逐字一致**（5 情境 × 3 候选首句，
  `expect` 只用于校准，判定不读它），内嵌为 Dart 常量（不新增 asset、不改 pubspec）。
- **v0.4.63 起用户界面不再显示**：设置页/文游页的「跑小齿评测」入口已移除。
  它测的是判定器与固定夹具的一致性，不是用户的角色；对用户没有意义。
- 仍保留在 `test/story_voice_test.dart` 做回归：15/15 判定一致、每条 `期望 vs 判定`。
- 判定口径：词表外公共术语 → dead；与既有信念 `contradicts` 短语矛盾 → dead；
  与旧回复 n-gram 重叠 ≥ 0.6 → fake_alive；否则 alive。
- 注意：第 5 个情景「卡住的齿轮」是**反面情景**（期望 0 条 alive），旧 UI 仍按
  「每情景 ≥2 alive」判它失败，所以显示 4/5；这是旧 UI 口径的缺陷，回归测试以
  「15/15 一致」为准。

## 4. 开关语义（`Settings.storyModeEnabled`）

| 状态 | 行为 |
|---|---|
| `false`（默认） | `storyStoreProvider` 产出 `enabled=false` 的 store；**不解析目录、不建文件、不读文件、不读 brain、页面 entry 置灰**；`/brain` 等既有功能完全不受影响。**
| `true` | 懒加载：第一次 `load()` 才读 `wenyou/story.json`；第一次写才创建 `<支持目录>/wenyou/`；之后每次 CRUD 原子写（先写 `story.json.tmp` 再 rename）。 |

- 开关值只存在 App 的既有 `Settings`（SharedPreferences 的 `story_mode_enabled`）里，
  **不改** `settings.dart` / `database.dart` / `g.dart` / `settings_screen.dart` / `pubspec.yaml`。
- 关闭后再打开：数据仍在 `story.json`；关闭期间不读写它（单测断言目录解析器 0 次调用）。
- brain 数据零变化的证明：`test/story_store_test.dart` 的「删除文游数据不影响 brain 行数与
  内容 hash」「演员卡只读」两条——先对 brain 做行数 + 内容 hash 指纹，做完全部文游
  CRUD/清空后指纹完全一致；端口读取也不改指纹。

## 5. 独立存储格式

文件：`<应用支持目录>/wenyou/story.json`（UTF-8、缩进 2、原子替换写入）。

```json
{
  "schema": 1,
  "current_story_id": "story-...",
  "stories":         [{ "id","title","scene","created_at","updated_at" }],
  "cast_bindings":   [{ "story_id","character_id","role_name","created_at" }],
  "beliefs":         [{ "id","character_id","topic","statement","confidence",
                        "anchor","evidence_turn_id","narrative","superseded_by","created_at" }],
  "vocabulary":      [{ "character_id","term","definition","origin","approved","created_at" }],
  "objects":         [{ "character_id","name","description","created_at" }],
  "felt":            [{ "session_id","turn_id","valence","arousal","focus","created_at" }],
  "events":          [{ "id","session_id","kind","payload","created_at" }]
}
```

- 语义对齐上游设计文档 §2 的 `wy_*`（story / cast_binding / belief / vocabulary / object /
  felt / events），字段 snake_case；排序/去重都在写入前做。
- 与 brain 只通过字符串 id 关联（`character_id` / `session_id` / `turn_id`），
  **没有外键、没有 JOIN brain 表**（本就不在同一连接/文件）。
- 坏 JSON / 不存在的文件：读取按空数据起步，不崩；下次写入覆盖。

## 6. 测试

```powershell
$flutter = 'C:\tools\flutter\bin\flutter.bat'
& $flutter test test\story_voice_test.dart test\story_store_test.dart test\story_ui_test.dart
& $flutter analyze --no-pub      # 期望：与基线相同的 11 issues，0 error
```

- `story_voice_test.dart`（23 条）：createBelief 合法/边界/序列化、supersede 与链、
  `validateVoice`（含 RegExp / ASCII 词边界 / 嵌套最长）、selfQuoteOverlap、metaphorPreserved、
  chooseBeliefs（话题/anchor/top-k/旧行/叙事态）、词表校验与子集、judgeVoiceLine 四类、
  内置夹具 5×3 判定与 4/5 通过、坏 JSON 降级、阈值默认值。
- `story_store_test.dart`（10 条）：开关关闭零副作用（目录解析器 0 次调用、目录不建）、
  懒加载与重开读回、剧情 CRUD、演员卡绑定/更换/解绑、信念 supersede 链与角色隔离、
  词汇新增/批准/去重/非法拒绝、objects/felt/events、清空数据后 brain 行数+hash 不变、
  存储文件不含 brain 表名、只读端口按角色隔离且不写 brain。
- `story_ui_test.dart`（2 条 widget 冒烟）：设置页不再出现「跑小齿评测」入口；
  点开关会写 `Settings.storyModeEnabled`。

## 7. 未做 / 待定（明确边界）

1. **不接 LLM**：本轮所有检查都是确定性规则；叙事态「从角色输出抽信念/词汇候选」的
   模型提示词与调用未做（设计 §9.2 仍待定）。
2. **叙事态门禁只做字段**：`narrative` 存在信念上、UI 可标记；「work 态零私人词泄漏」的
   真实聊天接线（注入段/后置观测）不在本轮——本轮只做可观测的数据与检查函数，
   **没有修改聊天主链路**。
3. **felt 只存不展示**（语义等 X 层定稿）；「即时体验影响措辞」的注入未接。
4. **公共术语表**仍是手填文本框（设计 §12 开放问题：域配置 / role profile 来源未定）。
5. **未做真实夹具抽样**：小齿夹具是构造场景（与上游一致）；真实用户叙事样本待补。
6. **未在真机跑 UI**：本轮以 `flutter analyze`（0 error）+ `flutter test`（含 widget 冒烟）
   验证；真机视觉/交互与「设置页插入后的截图」留给集成批次。
7. 设置页插入、分区标题替换、发布/同步清单排除 `wenyou/` 由其它批次负责（本批只新增文件）。
