# 文游 v2：叙事态注入 + 只读 brain 记忆（2026-12-10）

> 状态：**已落地**（`0.4.57+4570` 工作区；不改版本号，版本由总批次统一收）。
> 上游规格：`story-work/wenyou/DESIGN-wenyou-plugin.md` §6（注入）、§3（开关）、§1.3（只读窄接口）；
> 本批只做「叙事态注入 + 只读 brain 记忆接入聊天主链路」，不接 LLM。

## 1. 本批文件

| 文件 | 类型 | 说明 |
|---|---|---|
| `lib/core/story/story_session_meta.dart` | **新增** | 叙事态会话标记：`story.json` 的 `sessions` 区 + `wy_events(narrative-state)` 持久真值 |
| `lib/core/story/story_narrative.dart` | **新增** | 注入段渲染、注入顺序、4 类在线检查、只读端口组织、事件写入 |
| `lib/features/chat/chat_controller.dart` | 修改 | 叙事态识别；brain 注入之后追加文游段；叙事态 turn 不写 brain；落库后追加 `narrative-turn` |
| `test/story_narrative_test.dart` | **新增** | 16 条 |
| `docs/story-narrative-2026-12-10.md` | **新增** | 本文件 |

不改：`story_store.dart`（只用现有读/CRUD API）、`story_voice.dart`、`story_extractor.dart`
（本批写作时该文件尚未落地，未 import）、`settings.dart`/`settings_screen.dart`、
`database.dart`/`g.dart`、`chat_screen.dart`、`selection_menu.dart`、`pubspec.yaml`。

## 2. 开关语义（三层闸门）

注入/读取/写入全部按下面顺序短路，任一层不满足即**零副作用**：

```
① Settings.storyModeEnabled == true        // 插件总开关（设置页「文游模式」，默认关）
② StoryStore.enabled == true               // storyStoreProvider 随设置重建；关=不解析目录/不碰磁盘
③ 本会话 StorySessionMeta.markOf(session).narrative == true   // 会话级叙事态
```

| 状态 | story.json 读取 | brain 读取（StoryBrainPort） | 注入 | 写 story.json | 写 brain |
|---|---|---|---|---|---|
| 插件关（①=false） | ❌ 0 次 | ❌ | ❌ | ❌ | ❌（既有 brain 链路照旧） |
| 插件开、work 态（③=false） | 只读 `sessions`/事件判断叙事态（1 次小文件读） | ❌ 0 次 | ❌ | ❌ | ❌ |
| 插件开、叙事态（①②③=true） | ✅ | ✅ 只读绑定演员卡（隔离域） | ✅ 追加 | ✅ 检查/turn 事件 | **❌ 不写** |

> 说明：work 态的"零读取"= **零 brain 读取**（`portFactory` 不被调用，测试断言 `ports.count == 0`）；
> 判断"这一会话是不是叙事态"必须读一次 `story.json`（标记本身就在那里），这是唯一一次存储读。

## 3. 注入顺序与内容

`chat_controller._buildRequest` 里，易变注入挂在**最后一轮 user**（沿用既有前缀缓存策略）：

```
最后一条 user 消息内容 =
  [brain 注入段]              ← 既有逻辑原样（work 态）；叙事态 turn 跳过（见 §4）
  \n\n
  [【文游·口吻（叙事态）】]    ← 本批新增，永远追加在 brain 段之后，不覆盖
  \n\n
  用户原文
```

文游段结构（`renderStoryNarrativeSection`，整行预算，默认 900 字）：

```
【文游·口吻（叙事态）】
- 本场演员：<角色名>（普通角色卡 = 隔离域；以下只是她的看法，不是事实）
- 她以为：<statement>（确信 72%，锚：山坡上的石头）          ← ≤3 条，已修正旧行不注入
- 她的说法（解释只用这些词）：月亮的手 · 松手的瞬间         ← ≤8 个（只取当前信念用到的词）
- 此刻感受（只影响措辞，不写成事实）：石头的重量 · 心情 40 · 唤醒 40   ← ≤2 条（本会话最近）
【只读记忆（来自大脑；仅作连续性参考，不得当作剧情事实编造）】
- 事实（只读）：…
- 回忆（只读）：…                                           ← facts ≤4 / episodes ≤2
【约束（违反就算出戏）】
1) 不写别人心里怎么想：只写她的动作、她的话、她看到/听到的东西。
2) 不自我复述：不复述旧回复原句，也不重复上一轮用过的比喻。
3) 信念只能写「她以为 / 她觉得 / 她相信」；不把她的看法说成事实。
4) 注入的记忆之外一律说不知道；不编造新事实、新对象、新关系。
```

- 顺序保证：`composeInjectionWithNarrative(brain, story)` 只在 `story` 非空时追加，
  `brain` 文本一字不改（测试逐字节断言）；`story` 为空时返回原 brain 文本。
- 字符预算：固定头部 + 四条约束永远保留；超预算时按整行丢可选块（felt → 词汇 → 信念尾 → 记忆尾）。
- 没有绑定演员卡（`cast_id` 空）：不注入（`text == ''`），但仍算叙事态（不会误走 work 行为）。

## 4. 只读边界（文游轮不写 brain）

叙事态 turn 在 `chat_controller` 里对既有 brain 链路做了**写入闸门**：

| 既有 brain 写路径 | 叙事态 turn 处理 |
|---|---|
| `CharacterService.ensureForSession`（会建默认卡/写 sessions.character_id） | 改用 `_existingCharacterForSession()`，**只读已有卡** |
| 实体层 `BrainEntityStore.resolveForTurn/focusEntities`（写实体/焦点） | **跳过**（`settings.memoryEnabled && !narrativeTurn`） |
| `observeFactFeedback`（写事实确认/否定计数） | **跳过** |
| `brainService.buildInjection`（写 recall 注入记账） | **跳过**；记忆改由文游只读端口读 |
| `observeTurn` / 情绪 / 人格 / 事实抽取 / 角色 evidence / 实体字段抽取 / 角色 bootstrap | `_brainObserveTurn` 检测到叙事态直接 return |
| 文游自己的数据 | `recordStoryNarrativeTurn` 只写 `story.json` 的 events（`narrative-turn`） |

**只读端口**（`StoryBrainPort`，实现在 `story_brain_port.dart`，本批未改）：
只调用 `BrainStore` 的公开读方法（`recallCandidates` / `factsForPrompt` /
`recentEpisodes` / `mood` / `personaTraits`），参数是绑定的普通角色卡 id（隔离域），
端口没有写方法；读取结果只用于本轮组织语言，**不落回、不写回 brain**。

> 注意（副作用边界）：叙事态轮会跳过「事实确认/否定结算」；退出叙事态后，下一轮 work
> 会按上一轮真正注入过的事实再结算一次（可能延后一轮，不影响数据正确性）。
> 叙事态轮也跳过实体焦点/角色卡默认创建等写路径；这些数据在退出叙事态后由正常链路补上。

## 5. 在线小齿检查（每轮注入前，只记事件不阻断）

`runNarrativeChecks` 对「上一轮文游回复」（历史里最后一条 assistant）做 4 类确定性检查：

| # | 事件 kind | 判定 |
|---|---|---|
| ① | `voice-out-of-vocab` | 回复里出现「世界对象 / 信念锚」这类关键术语，但不在已批准词表 |
| ② | `voice-self-quote` | 与更早的助手回复 n-gram（n=5）重叠 ≥ 0.6 |
| ③ | `belief-conflict-unaware` | 回复提到信念的 anchor/topic，却没有任何「她以为/好像/可能…」标记 |
| ④ | `episode-metaphor-flattened` | 上一轮用户原文里的私人比喻词，在回复中保留比例 < 0.8（目标 ≥80%） |

- 纯函数、零模型调用；**只写 `wy_events`**（`recordStoryNarrativeChecks`，只写触发的检查），
  不改回复正文、不阻断请求；work 态不跑。
- 每轮落库后再追加一条 `narrative-turn`（payload：user/assistant message id、hadError、at），
  只写 `story.json`。

## 6. 叙事态标记的存储（`sessions` 区 + 事件真值）

- 规范位置：`story.json` 的 `sessions` 区：

```json
{"sessions":[
  {"session_id":"…","story_id":"…","cast_id":"…","narrative":1,"updated_at":"…"}
]}
```

- 为什么还有事件：`StoryStore` 的 JSON 序列化是**封闭**的（整包只写它认识的键），
  任何一次 store 写入（抽取器写 belief/felt、文游页加词等）都会丢掉未知键 `sessions`。
  因此 `setNarrative` 同时追加 `wy_events(kind='narrative-state')` 作为**持久真值**；
  `markOf` 先读镜像，镜像丢了就回放事件并**自愈**写回 `sessions`（测试覆盖）。
- 关闭插件/退出叙事态：`setNarrative(enabled:false)` 追加一条 `narrative:false` 状态事件；
  之后注入/读取/写 turn 全部停止（恢复 work 行为）；已有 `story.json` 数据原样保留。

## 7. 测试

```powershell
$flutter = 'C:\tools\flutter\bin\flutter.bat'
& $flutter test test\story_narrative_test.dart   # 16 条
& $flutter analyze --no-pub                      # 期望 11 issues / 0 error（与基线同）
```

`test/story_narrative_test.dart`（16 条）：

1. 叙事态标记持久化到 `story.json` 的 `sessions` 区（字段/数值）；
2. 插件关闭：标记/读取/注入零副作用，目录 resolver **0 次调用**（抛错也不触发）；
3. `storyEnabled=false`：零注入、端口 0 次；
4. work 态：零注入、端口 0 次（零 brain 读取）；
5. 叙事态开：注入段含口吻/演员/她以为（top-3，第 4 条不注入）/词汇子集/felt 最近 2 条/只读记忆标题与"不得当作剧情事实编造"/四条约束；
6. 注入顺序：brain 段在前、文游段在后，brain 原文逐字节不变；空段不改变 brain 文本；
7. 只读端口：只返回绑定隔离域（C1 可见、C2 不可见），读取+记 turn 后 brain 行数/hash 不变；
8. 4 类检查全触发 → 4 类事件落 `wy_events`（session 归属正确）；
9. 干净回复 → 4 类都不触发；
10. `narrative-turn` 只写叙事态会话（work 会话不写）；
11. 多会话隔离：A 叙事注入，B work 零注入，端口只被 A 调 1 次；
12. 退出叙事态（enabled:false）后零注入、端口 0 次；
13. store 写入丢掉 `sessions` 镜像后，叙事态仍从事件自愈（并补回镜像）；
14. 只读记忆条数受限（facts ≤4 / episodes ≤2，第 9 条不出现）；
15. 删除文游数据（`clearStoryData`）不影响 brain 行数/hash，叙事态随数据清空；
16. 渲染预算：`maxChars=320` 时总长 ≤320 且四条约束始终在。

## 8. 没做 / 待定

1. **没有叙事态开关 UI**：本批只提供 `StorySessionMeta.setNarrative` API（会话级）；
   聊天页/文游页的开关入口不在本批文件所有权内（`chat_screen.dart` 是用户 WIP），
   由后续批次接线。
2. **不接 LLM 抽取**：本批未 import/调用 `story_extractor.dart`（写作时该文件尚未落地）；
   4 类检查是确定性规则，不产 belief/vocabulary 候选。
3. **felt 只读展示，不反写**：felt 由抽取器/后续写入，本批只读最近 2 条做措辞。
4. **公共术语表**仍无 App 侧配置；在线检查的"词表外术语"以「世界对象 + 信念锚」为关键术语来源
   （注释与文档已写明口径），不是完整域术语表。
5. **缓存影响**：文游段与既有易变注入一样挂在最后一轮 user（不是 system 前缀），
   每轮变化只影响最后一条 user 之后的后缀，不破坏 system/历史前缀缓存。
6. **未真机验证**：以 `flutter analyze`（0 error）+ `flutter test`（见总数）验证；
   设置页插入、真机交互留集成批次。
