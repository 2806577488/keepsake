# 信号否定词 / 好感度回落 / 域角色红线保护（keepsake v0.4.55，2026-12-09）

基线真源：`dsh-brain` v2.3.1（`src/signals.js` / `src/mood.js` / `src/role.js`，
迁移清单见 `docs/MIGRATION-v2.3.1.md` §4）。本文记录 App 侧（Flutter/keepsake）的移植范围、
实现方式、兼容性与未做项。

改动文件（只有这四个 + 本文档）：

| 文件 | 改动 |
|---|---|
| `lib/core/brain/signals.dart` | 关键词命中改成「逐次出现 + 否定前缀跳过 + 英文词边界」 |
| `lib/core/brain/mood.dart` | 好感度渐近 + 负面回落；精力扣减下限；`changed` 语义；衰减不空转 |
| `lib/core/brain/brain_profile.dart` | 「整段 + 字符截断」改成「按块/按行收缩，红线永不丢」 |
| `test/brain_profile_test.dart` | 锁定新契约：按整行丢、不切半句 |
| `test/brain_signals_mood_test.dart`（新增） | 否定词 / `好吧` / 好感度 / 精力下限 / 红线保护 |

**未改**：`pubspec.yaml` 版本号（由另一位同学统一升到 0.4.55）、
`brain_store.dart / brain_service.dart / brain_types.dart / database*.dart / chat_controller.dart / settings.dart`
（别人负责）；`renderSpecialtySection` / `analyzeUserText` / `MoodUpdate` 的**公开签名保持兼容**。

---

## 1. 信号（`signals.dart`）

问题：v0.4.5x 是 `text.contains(word)`——「我不累」含「累」→ 算累；「不开心」含「开心」→
算开心；`emoji` 含 `emo` → 算难过。情绪层/人格层都吃这份信号，方向会被判反。

实现（对齐基线）：

1. **逐次出现**：一个词在文本里出现多次时逐处判断（不再只看第一处），任何一处没被否定
   就算命中。
2. **否定前缀**：命中位置前紧挨的 1–3 个字落在下表 → 跳过该次命中。
   `不怎么 / 毫不 / 並不 / 并不 / 不太 / 才不 / 不 / 没 / 无 / 未 / 非`
   - **不含「别」**：「别烦我 / 别急」是祈使，当否定会把真实情绪判反（`别烦我` 仍是 frustrated）。
   - 例外表 `特别 / 个别 / 分别`：`特别累` 不算否定。
3. **英文词边界**：纯 ASCII 词（`emo` / `thx` / `thanks`）要求左右不是字母数字，
   `emoji` 不再命中 `emo`，`thanksgiving` 不再命中 `thanks`。
4. **question 不再算「吧」**：现状代码本来就没有「吧」分支（`好吧` 一直是 false），
   本次补注释 + 回归测试锁定；`吗 / 呢 / 嘛 / 么 / ？ / 怎么 / 为什么 / 如何 / 是不是` 保持。

验收（`test/brain_signals_mood_test.dart`）：`我不累 / 不困 / 今天不加班了 / 今天不太累 /
并不太累` → `tired=false`；`不开心 / 并不爽 / 一点也不开心` → `joy=false`；
`太累了 / 特别累 / 加班到很晚，好累` → `tired=true`；`不辛苦` → `thanks=false`；
`不喜欢你` → `affection=false`；`emoji` → `sad=false`；`好吧` → `question=false`。

> 保留 `isPraised` 导出与现有调用方（它只是 `analyzeUserText(text).thanks` 的包装）。

## 2. 情绪（`mood.dart`）

### 2.1 好感度：渐近增长 + 负面回落

- 旧：`thanks` → `affection += 0.06`（固定），只升不降；10 轮「谢谢」顶到 1.0 且之后不降。
- 新：`affection += 0.06 × (1 - affection)`（渐近，永远到不了 1.0）；
  关系信号（`喜欢你 / 陪我`）同样渐近：`+= 0.05 × (1 - affection)`；
  `(frustrated || sad) && !thanks` → 每轮最多 `-0.01`（一个 `if` 块只执行一次）；最后 `clamp01`。

数值（基线同款）：从 0.45 起，10 轮「谢谢」→ **0.7038**；再来 5 轮「难过」→ **0.6538**。
（渐近公式：`1 - 0.55 × 0.94^10`。）

**为什么好感度不走 EMA**：`valence / energy` 的规则增量较大（±0.10），EMA（35%）用来防
"一句话翻脸"；好感度增量本来就 ≤0.06 / ≤0.01，再过 EMA 会缩成 0.021 / 0.0035，
和基线"每轮 +0.06×(1-a) / 负面每轮至多 -0.01"的语义对不上，也会让负面回落几乎看不见。
所以好感度直接作用在衰减后的值上，并保持 clamp。

### 2.2 精力下限

`tired` 扣减改为 `energy = max(0.05, energy - 0.12)`（先算目标值，再走 EMA）；
连续疲劳会逼近 0.05 但不会到 0（40 轮「好累」实测仍 ≥ 0.05）。

### 2.3 深夜 / 衰减

- 深夜（0–6 点）额外 `energy -0.05 / valence -0.02`。App 侧**只有助手自己一份 mouth 状态**
  （用户侧情绪不在 App 建模），所以"深夜只压 self"天然成立，不需要再分 side。
- 数值没有任何变化时 `applyMoodDecay` 返回**原对象**（不刷新 `updatedAt`），避免"每轮都像
  刚更新过"。

### 2.4 `changed`：数值没变就不该写轨迹行

`saveMood` 会无条件插一条 `mood_history`（`brain_store.dart:449` 的 `saveMood`，insert 在
`:466`），而 `brain_service.observeTurn` 每轮都调它（`brain_service.dart:309`）——数值没变
也写轨迹。`MoodUpdate` 新增 `changed`（可选字段，默认 `false`，兼容现有构造），
`_valuesMoved` 用 1e-9 容差比较 valence/energy/affection/name。

**需要调用方跟进的一行**（不在本次改动范围，属于 `brain_service.dart` 的文件所有权）：

```dart
// brain_service.dart:309 附近
if (update.changed) {
  await _store.saveMood(characterId, update.state, reason: update.reason);
}
```

改完之后：中性闲聊不再产轨迹行；衰减真的改了数值 / 信号触发更新才写。

## 3. 域角色（`brain_profile.dart`）

问题：旧实现是"整段自由文本 + `maxChars` 字符级截断"——超预算时直接切一刀，
用户写的「红线」可能被切成半句、甚至整段消失（"红线永不丢"名不副实）。

新实现（纯函数，零新依赖，签名不变：`renderSpecialtySection(String? rules, {int maxChars})`）：

1. **切块**（按标题行）：
   - `【…】` 独占一行（如 `【用户画像】`、`【专业规范】`、`【红线】`）；
   - Markdown 标题 `#` ~ `######`（如 `## 红线`）；
   - 单独写成一行/条目的红线：`红线：…`、`- 红线：…`、`1. 红线 …`——这一行自己成为
     一个红线块（永不丢），其后的无标题续行另起一个"规范"块。
2. **分类**：
   - 红线块：标题/行首含 `红线 / 禁忌 / 禁止`；
   - 画像块：标题含 `画像 / 偏好 / 习惯 / 擅长 / 风格 / 语气 / 沟通 / 个人信息`；
   - 其余（含没有标题的自由文本）一律按**规范块**。
3. **收缩顺序**（超预算时）：画像块（从后往前，逐行丢）→ 规范块（从后往前，逐行丢）→
   **红线永不丢**；每次丢的是**整行**，行删光后丢掉整个块头。
4. **允许超出**：如果只剩红线仍超预算，直接返回超出预算的文本（宁可不注入别的，不切红线）。
5. **不做字符级截断**：没有 `substring`、没有 `…` 省略号。
6. **预算语义**：`maxChars` 只算正文（不含 `【专业规范】` 标题行），与旧实现一致；
   下限 32 字（旧行为：极小的 `maxChars` 也不会渲染空标题）。

边界行为：

- 没有标题的自由文本 = 一个规范块；超预算时**整块按行丢**（单行超长文本放不下 → 返回空串，
  宁可不注入也不切半句）。
- 正文全被丢弃时返回空串（不注入只有标题的空段）。
- 渲染是确定性的（不掺时间/随机），不破坏前缀缓存（`cache_stability_test.dart` 仍通过）。

验收（`test/brain_signals_mood_test.dart` 的 `brain_profile 红线保护` 组）：
画像+规范+红线构造超预算文本 → 画像先丢、`【红线】` 与每条红线完整保留、输出每行都是原文
完整行；只有红线且超预算 → 允许超出且红线不少一个字；`红线：…` 行内形式与 `## 红线` 同样受保护。

## 4. 测试

```bash
flutter analyze                 # 11 issues / 0 error（与改动前一致，本改动不新增）
flutter test                    # 本轮新增 18 条用例；全量 175/176 通过
flutter test test/brain_signals_mood_test.dart test/brain_profile_test.dart   # 23 条，全过
```

- `test/brain_profile_test.dart`：把旧的「超长截断并加省略号」改成「按整行丢、不切半句」，
  其余用例不变。
- `test/brain_signals_mood_test.dart`（新增 18 条）：信号否定词 6 条、情绪 7 条、红线保护 5 条。
- 全量目前唯一失败是 `test/brain_case_test.dart` 的「DB schema schemaVersion=7」——
  属于另一位同学正在做的 DB 改造中间态，本改动没有触及 DB。

## 5. 未做 / 有争议

1. **轨迹行 gate 需要另一个文件的改动**：`MoodUpdate.changed` 已就绪，但
   `brain_service.dart:297` 的 `saveMood` 调用需要加 `if (update.changed)`（见 §2.4）。
   本次按文件所有权没有动它。
2. **无标题自由文本超预算 = 整块丢**：没有标题就分不出"画像 / 规范 / 红线"，
   保守处理是整块丢弃而不是切半句；用户应把红线写成 `红线：…` 或 `【红线】` 段才保证保留。
3. **`kSpecialtyMaxChars` 预算不含标题行**：沿用旧语义（调用方 `chat_controller.dart:1376`
   只把返回值拼进 system，不做二次裁剪），未改默认值 1200。
4. **question 里的「吧」**：现状代码本来就没有把「吧」当疑问，本次只补注释与回归测试
   （任务描述里"不再算"在 App 侧已经是既成事实）。
5. **好感度不走 EMA** 是本次的实现决策（理由见 §2.1）；如果后续要把三通道统一成 EMA，
   需要同时把 EMA 系数按通道调小，否则负面回落会几乎不可见。
