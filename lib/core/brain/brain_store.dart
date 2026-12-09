/// Keepsake（留声）— 「自带大脑」的本机存储层（drift / SQLite）。
///
/// 只做搬运：把 `lib/core/brain/*` 的纯逻辑结果写进 v4 新增的 6 张表，或从表里读出来。
/// 原文（`messages.content`）是唯一事实来源，这里**不删、不改任何消息**；
/// `memory_episodes.turn_ids_json` 只是指针。
///
/// **记忆隔离（硬规则）**：所有读写都带 `characterId`。
/// 六个记忆/情绪/人格表都按角色分区，任何查询都先按 `character_id` 过滤——
/// 跨角色既写不进去，也召不回来。
library;

import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../chat/blocks.dart' as blk;
import '../db/database.dart';
import 'brain_types.dart';
import 'fact_extractor.dart' show trimFactText;
import 'mood.dart';
import 'persona.dart';
import 'recall.dart';

const Uuid _uuid = Uuid();

/// 设置页展示用的汇总。
class BrainStats {
  const BrainStats({
    this.userFacts = 0,
    this.selfFacts = 0,
    this.episodes = 0,
    this.moodName = '',
    this.consolidatedTurns = 0,
  });

  final int userFacts;
  final int selfFacts;
  final int episodes;
  final String moodName;

  /// 已整理进 episode 的轮次数。
  final int consolidatedTurns;

  bool get isEmpty => userFacts == 0 && selfFacts == 0 && episodes == 0;

  @override
  String toString() =>
      'BrainStats(facts=$userFacts/$selfFacts, episodes=$episodes)';
}

/// 大脑存储。所有方法都可能抛（调用方统一 try/catch 静默）。
class BrainStore {
  BrainStore(this.db);

  final AppDatabase db;

  // -------------------------------------------------------------------------
  // facts
  // -------------------------------------------------------------------------

  /// 一侧事实（默认全部；可给 `scopeKind/scopeId` 只看某个作用域）。
  Future<List<MemoryFact>> factsOf(
    String side, {
    required String characterId,
    String? scopeKind,
    String? scopeId,
  }) async {
    final query = db.select(db.memoryFacts)
      ..where((t) => t.side.equals(side) & t.characterId.equals(characterId));
    final kind = (scopeKind ?? '').trim();
    if (kind.isNotEmpty) {
      query.where((t) => t.scopeKind.equals(kind));
      final id = (scopeId ?? '').trim();
      if (id.isNotEmpty) query.where((t) => t.scopeId.equals(id));
    }
    final rows = await (query
          ..orderBy(<OrderingTerm Function(MemoryFacts)>[
            (t) => OrderingTerm(expression: t.weight, mode: OrderingMode.desc),
            (t) => OrderingTerm(
                  expression: t.updatedAt,
                  mode: OrderingMode.desc,
                ),
          ]))
        .get();
    return rows.map(_factOf).toList(growable: false);
  }

  Future<List<MemoryFact>> allFacts({required String characterId}) async {
    final rows = await (db.select(db.memoryFacts)
          ..where((t) => t.characterId.equals(characterId)))
        .get();
    return rows.map(_factOf).toList(growable: false);
  }

  /// 注入用：按当前上下文筛出**可见**事实（v2.3.2，fail-closed），再按相关度挑。
  ///
  /// - `global` 处处可见；
  /// - `session` 只在 `sessionId` 相同时可见；
  /// - `character` 只在 `characterId` 相同时可见；
  /// - `entity` 只在本轮【当前对象】`entityIds` 里时可见；
  /// - 拿不到会话/角色/焦点 → 对应作用域不可见（宁可少注入，不跨对象硬塞）；
  /// - `filterEnabled: false` 退回 v2.3.1 的"全池"行为（排障/滚动升级用）。
  Future<List<MemoryFact>> factsForPrompt(
    String side, {
    required String characterId,
    String query = '',
    int limit = kRecallFactLimit,
    String? sessionId,
    List<String> entityIds = const <String>[],
    bool filterEnabled = true,
  }) async {
    if (limit <= 0) return const <MemoryFact>[];
    final pool = await factsOf(side, characterId: characterId);
    final visible = filterEnabled
        ? pool
            .where(
              (fact) => fact.visibleIn(
                sessionId: sessionId,
                characterId: characterId,
                entityIds: entityIds,
              ),
            )
            .toList(growable: false)
        : pool;
    if (visible.isEmpty) return const <MemoryFact>[];
    return selectFacts(visible, query, limit: limit);
  }

  /// 手工 / 显式写入一条事实（默认 `global`，可指定 session/entity/character）。
  ///
  /// v2.3.4：默认 `sourceKind='user_said'`（人工补写 = 对话里明确的事实），可显式传
  /// `inferred` / `tool_result` / `consolidated`。
  ///
  /// @returns 实际写入/合并的条数（0 = 空文本被忽略）。
  Future<int> upsertFact({
    required String characterId,
    required String side,
    required String text,
    String kind = 'other',
    double weight = 0.5,
    String scopeKind = 'global',
    String scopeId = '',
    String? sourceSession,
    String sourceKind = 'user_said',
  }) =>
      mergeFacts(
        side,
        <FactCandidate>[
          FactCandidate(
            text: text,
            kind: kind,
            weight: weight,
            scopeKind: scopeKind,
            scopeId: scopeId,
            sourceSession: sourceSession,
            sourceKind: sourceKind,
          ),
        ],
        characterId: characterId,
      );

  // -------------------------------------------------------------------------
  // v2.3.4（P0a）：置信度 / 确认否定
  // -------------------------------------------------------------------------

  /// 一条事实的置信信息（找不到返回 null）。
  Future<
      ({
        String id,
        double conf,
        String sourceKind,
        int nPlus,
        int nMinus,
        double weight,
      })?> confidenceOf(String id) async {
    final row = await (db.select(db.memoryFacts)
          ..where((t) => t.id.equals(id)))
        .getSingleOrNull();
    if (row == null) return null;
    final nPlus = row.nPlus;
    final nMinus = row.nMinus;
    return (
      id: row.id,
      conf: factConfidence(nPlus, nMinus),
      sourceKind: normalizeFactSource(row.sourceKind),
      nPlus: nPlus,
      nMinus: nMinus,
      weight: row.weight,
    );
  }

  /// 用户确认/否定一条事实：`delta > 0` → `n_plus += 1`；`delta < 0` → `n_minus += 1`
  /// 且 `weight - 0.05`（下限 0.05）。计数只由**用户反馈**驱动，不接 `used/ignored`。
  ///
  /// @returns 更新后的信息；id 不存在返回 null。
  Future<
      ({
        String id,
        double conf,
        String sourceKind,
        int nPlus,
        int nMinus,
        double weight,
      })?> confirmFact(String id, {int delta = 1}) async {
    final row = await (db.select(db.memoryFacts)
          ..where((t) => t.id.equals(id)))
        .getSingleOrNull();
    if (row == null) return null;
    final up = delta > 0 ? 1 : 0;
    final down = delta < 0 ? 1 : 0;
    final nextPlus = row.nPlus + up;
    final nextMinus = row.nMinus + down;
    final nextWeight = delta < 0
        ? (row.weight - 0.05 < 0.05 ? 0.05 : row.weight - 0.05)
        : row.weight;
    await (db.update(db.memoryFacts)..where((t) => t.id.equals(id))).write(
      MemoryFactsCompanion(
        nPlus: Value(nextPlus),
        nMinus: Value(nextMinus),
        weight: Value(nextWeight),
        updatedAt: Value(DateTime.now()),
      ),
    );
    return confidenceOf(id);
  }

  // -------------------------------------------------------------------------
  // v2.3.5（P0.5）：U 层 —— 设备级用户档案（白名单；只显式写入）
  // -------------------------------------------------------------------------

  /// U 层全部字段（按白名单顺序）。
  Future<List<UserProfileEntry>> listUserProfile() async {
    final rows = await (db.select(db.userProfiles)).get();
    final order = <String, int>{
      for (var i = 0; i < kUserProfileFields.length; i++)
        kUserProfileFields[i]: i,
    };
    final entries = rows.map(_userProfileOf).toList(growable: false);
    final sorted = entries.toList()
      ..sort(
        (left, right) =>
            (order[left.field] ?? 99) - (order[right.field] ?? 99),
      );
    return sorted;
  }

  /// U 层里**可以注入给角色**的字段：`shareable=1`，或 safety/pinned（安全字段无条件包含）。
  ///
  /// 排序：安全/固定注入字段在前（预算极紧时优先保留），其余按白名单顺序。
  Future<List<UserProfileEntry>> userProfileForPrompt() async {
    final rows = await listUserProfile();
    final injectable =
        rows.where((row) => row.injectable).toList(growable: false);
    final safety = injectable
        .where((row) => row.safety == 1 || row.pinned == 1)
        .toList(growable: false);
    final others = injectable
        .where((row) => row.safety == 0 && row.pinned == 0)
        .toList(growable: false);
    return <UserProfileEntry>[...safety, ...others];
  }

  /// 写一个 U 字段（**只有显式入口会调用这里；自动抽取永远不写 U**）。
  ///
  /// - 白名单外的字段直接拒绝（`{ok:false, reason:'unknown-field'}`）；
  /// - 安全字段（过敏/禁忌/医疗警告/紧急联系人）强制 `safety=1/pinned=1/shareable=1`；
  /// - 用户显式声明默认 `source='user_declared'`、`confirmed=1`；迁移来的旧名字是
  ///   `inferred/0`。
  Future<({bool ok, String? reason, String field, UserProfileEntry? entry})>
      upsertUserProfile({
    required String field,
    required String value,
    bool? shareable,
    bool? safety,
    bool? pinned,
    bool? confirmed,
    String? source,
  }) async {
    final key = field.trim();
    if (!kUserProfileFields.contains(key)) {
      return (ok: false, reason: 'unknown-field', field: key, entry: null);
    }
    final text = value.trim();
    if (text.isEmpty) {
      return (ok: false, reason: 'empty-value', field: key, entry: null);
    }
    final safetyField = kUserProfileSafetyFields.contains(key);
    // 安全字段（过敏/禁忌/医疗警告/紧急联系人）**强制** safety/pinned/shareable=1，
    // 不提供关闭开关（迁移 §5）；调用方显式传 false 也不生效。
    final safetyFlag = safetyField || (safety ?? false);
    final pinnedFlag = safetyField || (pinned ?? false);
    final shareableFlag = safetyField || (shareable ?? true);
    final sourceValue = (source ?? '').trim().isEmpty
        ? (key == 'name' && confirmed == false ? 'inferred' : 'user_declared')
        : source!.trim();
    final confirmedFlag = confirmed ?? (sourceValue == 'user_declared');
    await db.into(db.userProfiles).insertOnConflictUpdate(
          UserProfilesCompanion.insert(
            field: key,
            value: Value(text),
            shareable: Value(shareableFlag ? 1 : 0),
            safety: Value(safetyFlag ? 1 : 0),
            pinned: Value(pinnedFlag ? 1 : 0),
            confirmed: Value(confirmedFlag ? 1 : 0),
            source: Value(sourceValue),
            updatedAt: Value(DateTime.now()),
          ),
        );
    final row = await (db.select(db.userProfiles)
          ..where((t) => t.field.equals(key)))
        .getSingleOrNull();
    return (
      ok: true,
      reason: null,
      field: key,
      entry: row == null ? null : _userProfileOf(row),
    );
  }

  UserProfileEntry _userProfileOf(UserProfileRow row) => UserProfileEntry(
        field: row.field,
        value: row.value,
        shareable: row.shareable,
        safety: row.safety,
        pinned: row.pinned,
        confirmed: row.confirmed,
        source: row.source,
        updatedAt: row.updatedAt,
      );

  /// 某个角色卡是否已经有人格倾向行（导入整理在"记忆关闭"时用它做幂等）。
  Future<bool> hasPersonaTraits(String characterId) async {
    final row = await (db.select(db.personaTraitRows)
          ..where((t) => t.characterId.equals(characterId))
          ..limit(1))
        .getSingleOrNull();
    return row != null;
  }

  MemoryFact _factOf(MemoryFactRow row) => MemoryFact(
        id: row.id,
        side: row.side,
        text: row.factText,
        weight: row.weight,
        createdAt: row.createdAt,
        updatedAt: row.updatedAt,
        lastUsedAt: row.lastUsedAt,
        useCount: row.useCount,
        scopeKind: row.scopeKind,
        scopeId: row.scopeId,
        sourceSession: row.sourceSession,
        sourceKind: normalizeFactSource(row.sourceKind),
        nPlus: row.nPlus,
        nMinus: row.nMinus,
      );

  /// 并入一批候选事实：**同一作用域内**相似度 ≥0.8 视为同一条（权重微增），否则新增；
  /// 每侧超过 [kMaxFactsPerSide] 时按「权重 × 新近度」淘汰最弱的一条。
  ///
  /// v2.3.2 作用域归因（对齐 dsh-brain `applyFacts`）：
  /// - 候选自带 `scopeKind/scopeId` 时按它写（LLM 补充/手工写入）；
  /// - 否则长期画像类（[kGlobalFactKinds]）→ `global`；
  /// - 其余（`event` / `other`）→ `session`（来源 = 候选的 `sourceSession` 或本次 [sessionId]）；
  /// - 没有会话 id → 一律 `global`（宁可全局可见，也不静默丢事实）。
  ///
  /// 合并只在同一 `(scopeKind, scopeId)` 内发生：同一句话在"某会话"和"某对象"下各存一条。
  ///
  /// @returns 实际新增 + 合并的条数。
  Future<int> mergeFacts(
    String side,
    List<FactCandidate> incoming, {
    required String characterId,
    DateTime? now,
    String sessionId = '',
    String sourceKind = 'user_said',
  }) async {
    if (incoming.isEmpty) return 0;
    final at = now ?? DateTime.now();
    final existing = List<MemoryFact>.of(
      await factsOf(side, characterId: characterId),
    );
    var changed = 0;

    ({String scopeKind, String scopeId, String? sourceSession}) scopeOf(
      FactCandidate item,
    ) {
      final explicitKind = (item.scopeKind ?? '').trim();
      if (explicitKind.isNotEmpty) {
        final normalized = normalizeFactScope(explicitKind, item.scopeId);
        final source = (item.sourceSession ?? '').trim();
        return (
          scopeKind: normalized.scopeKind,
          scopeId: normalized.scopeId,
          sourceSession: source.isEmpty ? null : source,
        );
      }
      final source = (item.sourceSession ?? sessionId).trim();
      final global =
          source.isEmpty || kGlobalFactKinds.contains(item.kind.trim());
      return (
        scopeKind: global ? 'global' : 'session',
        scopeId: global ? '' : source,
        sourceSession: source.isEmpty ? null : source,
      );
    }

    for (final item in incoming) {
      final text = trimFactText(item.text);
      if (text.isEmpty) continue;
      final scope = scopeOf(item);
      // v2.3.4（P0a）：来源种类 —— 逐条优先，否则用调用方默认（规则抽取 = user_said）。
      final itemSource = normalizeFactSource(item.sourceKind ?? sourceKind);
      final scopeKey = factScopeKey(scope.scopeKind, scope.scopeId);
      MemoryFact? match;
      for (final fact in existing) {
        if (fact.scopeKey != scopeKey) continue;
        if (textSimilarity(fact.text, text) >= 0.8) {
          match = fact;
          break;
        }
      }
      if (match != null) {
        // v2.3.4：合并到已有行时**保留原行的来源与确认计数**（不把 user_said 降级成
        // inferred，也不把用户确认次数清零）。
        final nextText = text.length > match.text.length ? text : match.text;
        final nextWeight = clamp01(match.weight + 0.04);
        final index = existing.indexOf(match);
        final updated = MemoryFact(
          id: match.id,
          side: side,
          text: nextText,
          weight: nextWeight,
          createdAt: match.createdAt,
          updatedAt: at,
          lastUsedAt: match.lastUsedAt,
          useCount: match.useCount,
          scopeKind: match.scopeKind,
          scopeId: match.scopeId,
          sourceSession: match.sourceSession ?? scope.sourceSession,
          sourceKind: match.sourceKind,
          nPlus: match.nPlus,
          nMinus: match.nMinus,
        );
        existing[index] = updated;
        await (db.update(db.memoryFacts)..where((t) => t.id.equals(match!.id)))
            .write(
          MemoryFactsCompanion(
            factText: Value(nextText),
            weight: Value(nextWeight),
            updatedAt: Value(at),
          ),
        );
        changed += 1;
        continue;
      }
      final fact = MemoryFact(
        id: _uuid.v4(),
        side: side,
        text: text,
        weight: clamp01(item.weight),
        createdAt: at,
        updatedAt: at,
        scopeKind: scope.scopeKind,
        scopeId: scope.scopeId,
        sourceSession: scope.sourceSession,
        sourceKind: itemSource,
      );
      await db.into(db.memoryFacts).insert(
            MemoryFactsCompanion.insert(
              id: fact.id,
              characterId: Value(characterId),
              side: side,
              factText: Value(fact.text),
              weight: Value(fact.weight),
              createdAt: Value(at),
              updatedAt: Value(at),
              scopeKind: Value(fact.scopeKind),
              scopeId: Value(fact.scopeId),
              sourceSession: Value(fact.sourceSession),
              sourceKind: Value(fact.sourceKind),
            ),
          );
      existing.add(fact);
      changed += 1;
    }

    // 每侧上限：淘汰保留分数最低的。
    while (existing.length > kMaxFactsPerSide) {
      var worstIndex = 0;
      var worstScore = double.infinity;
      for (var i = 0; i < existing.length; i++) {
        final score = _factKeepScore(existing[i], at);
        if (score < worstScore) {
          worstScore = score;
          worstIndex = i;
        }
      }
      final removed = existing.removeAt(worstIndex);
      await (db.delete(db.memoryFacts)..where((t) => t.id.equals(removed.id)))
          .go();
    }
    return changed;
  }

  double _factKeepScore(MemoryFact fact, DateTime now) {
    final at = fact.updatedAt ?? fact.createdAt;
    if (at == null) return fact.weight * 0.5;
    final days = now.difference(at).inMinutes / (60 * 24);
    final recency = 1 / (1 + (days < 0 ? 0 : days) / 14);
    return fact.weight * recency;
  }

  /// 标记「这句用上了」：`last_used_at` 更新、`use_count + 1`。
  Future<void> markFactsUsed(
    String characterId,
    List<String> ids,
  ) async {
    for (final id in ids) {
      final row = await (db.select(db.memoryFacts)
            ..where(
              (t) => t.id.equals(id) & t.characterId.equals(characterId),
            ))
          .getSingleOrNull();
      if (row == null) continue;
      await (db.update(db.memoryFacts)..where((t) => t.id.equals(id))).write(
        MemoryFactsCompanion(
          useCount: Value(row.useCount + 1),
          lastUsedAt: Value(DateTime.now()),
        ),
      );
    }
  }

  // -------------------------------------------------------------------------
  // episodes
  // -------------------------------------------------------------------------

  Future<List<MemoryEpisode>> recentEpisodes({
    required String characterId,
    int limit = 40,
  }) async {
    final rows = await (db.select(db.memoryEpisodes)
          ..where((t) => t.characterId.equals(characterId))
          ..orderBy(<OrderingTerm Function(MemoryEpisodes)>[
            (t) => OrderingTerm(
                  expression: t.createdAt,
                  mode: OrderingMode.desc,
                ),
          ])
          ..limit(limit))
        .get();
    return rows.map(_episodeOf).toList(growable: false);
  }

  MemoryEpisode _episodeOf(MemoryEpisodeRow row) {
    var turnIds = const <String>[];
    try {
      final decoded = jsonDecode(row.turnIdsJson);
      if (decoded is List) {
        turnIds = decoded.whereType<String>().toList(growable: false);
      }
    } catch (_) {
      turnIds = const <String>[];
    }
    return MemoryEpisode(
      id: row.id,
      sessionId: row.sessionId,
      summary: row.summary,
      salience: row.salience,
      turnIds: turnIds,
      valence: row.mood,
      createdAt: row.createdAt,
      lastUsedAt: row.lastUsedAt,
    );
  }

  Future<void> addEpisode({
    required String characterId,
    required String sessionId,
    required List<String> turnIds,
    required String summary,
    double? valence,
    double salience = 0.5,
    DateTime? now,
  }) async {
    final at = now ?? DateTime.now();
    await db.into(db.memoryEpisodes).insert(
          MemoryEpisodesCompanion.insert(
            id: _uuid.v4(),
            characterId: Value(characterId),
            sessionId: Value(sessionId),
            turnIdsJson: Value(jsonEncode(turnIds)),
            summary: Value(summary),
            mood: Value(valence),
            salience: Value(clamp01(salience)),
            createdAt: Value(at),
          ),
        );
  }

  Future<void> markEpisodesUsed(
    String characterId,
    List<String> ids,
  ) async {
    for (final id in ids) {
      await (db.update(db.memoryEpisodes)
            ..where(
              (t) => t.id.equals(id) & t.characterId.equals(characterId),
            ))
          .write(
        MemoryEpisodesCompanion(lastUsedAt: Value(DateTime.now())),
      );
    }
  }

  // -------------------------------------------------------------------------
  // mood
  // -------------------------------------------------------------------------

  Future<MoodState?> mood(String characterId) async {
    final row = await (db.select(db.moodStates)
          ..where((t) => t.characterId.equals(characterId)))
        .getSingleOrNull();
    if (row == null) return null;
    return MoodState(
      name: row.name,
      valence: row.valence,
      affection: row.affection,
      energy: row.energy,
      updatedAt: row.updatedAt,
    );
  }

  /// 写入当前情绪 + 追加一条轨迹，并把轨迹裁剪到 [kMoodHistoryLimit] 条。
  Future<void> saveMood(
    String characterId,
    MoodState state, {
    required String reason,
    DateTime? now,
  }) async {
    final at = now ?? DateTime.now();
    await db.into(db.moodStates).insertOnConflictUpdate(
          MoodStatesCompanion.insert(
            characterId: characterId,
            name: Value(state.name),
            valence: Value(state.valence),
            affection: Value(state.affection),
            energy: Value(state.energy),
            updatedAt: Value(at),
          ),
        );
    await db.into(db.moodHistory).insert(
          MoodHistoryCompanion.insert(
            characterId: Value(characterId),
            name: Value(state.name),
            valence: Value(state.valence),
            affection: Value(state.affection),
            energy: Value(state.energy),
            reason: Value(reason),
            createdAt: Value(at),
          ),
        );
    final rows = await (db.select(db.moodHistory)
          ..where((t) => t.characterId.equals(characterId))
          ..orderBy(<OrderingTerm Function(MoodHistory)>[
            (t) => OrderingTerm(expression: t.id, mode: OrderingMode.asc),
          ]))
        .get();
    final overflow = rows.length - kMoodHistoryLimit;
    if (overflow > 0) {
      final ids = <int>[for (var i = 0; i < overflow; i++) rows[i].id];
      await (db.delete(db.moodHistory)..where((t) => t.id.isIn(ids))).go();
    }
  }

  // -------------------------------------------------------------------------
  // persona
  // -------------------------------------------------------------------------

  Future<PersonaTraits> personaTraits(String characterId) async {
    final rows = await (db.select(db.personaTraitRows)
          ..where((t) => t.characterId.equals(characterId)))
        .get();
    if (rows.isEmpty) return PersonaTraits.baseline();
    final user = <String, double>{};
    final self = <String, double>{};
    DateTime? userUpdatedAt;
    DateTime? selfUpdatedAt;
    for (final row in rows) {
      if (row.side == 'self') {
        self[row.key] = row.value;
        if (selfUpdatedAt == null || row.updatedAt.isAfter(selfUpdatedAt)) {
          selfUpdatedAt = row.updatedAt;
        }
      } else {
        user[row.key] = row.value;
        if (userUpdatedAt == null || row.updatedAt.isAfter(userUpdatedAt)) {
          userUpdatedAt = row.updatedAt;
        }
      }
    }
    for (final key in kUserTraitKeys) {
      user.putIfAbsent(key, () => kDefaultUserBaseline[key] ?? 0.5);
    }
    for (final key in kSelfTraitKeys) {
      self.putIfAbsent(key, () => kDefaultSelfBaseline[key] ?? 0.5);
    }
    return PersonaTraits(
      user: user,
      self: self,
      userUpdatedAt: userUpdatedAt,
      selfUpdatedAt: selfUpdatedAt,
    );
  }

  /// 写回两侧倾向；值有变化的键 `hit_count + 1`。
  Future<void> savePersonaTraits(
    String characterId,
    PersonaTraits traits, {
    DateTime? now,
  }) async {
    final at = now ?? DateTime.now();
    final existing = await (db.select(db.personaTraitRows)
          ..where((t) => t.characterId.equals(characterId)))
        .get();
    final hits = <String, int>{
      for (final row in existing) '${row.side}/${row.key}': row.hitCount,
    };
    Future<void> writeSide(
      String side,
      Map<String, double> values,
      Map<String, double> baseline,
    ) async {
      for (final entry in values.entries) {
        final key = '${side}/${entry.key}';
        final previous = existing.firstWhere(
          (row) => row.side == side && row.key == entry.key,
          orElse: () => PersonaTraitRow(
            characterId: characterId,
            side: side,
            key: entry.key,
            value: entry.value,
            baseline: baseline[entry.key] ?? 0.5,
            hitCount: 0,
            updatedAt: at,
          ),
        );
        final changed = (previous.value - entry.value).abs() > 1e-6;
        final hitCount = (hits[key] ?? previous.hitCount) + (changed ? 1 : 0);
        await db.into(db.personaTraitRows).insertOnConflictUpdate(
              PersonaTraitRowsCompanion.insert(
                characterId: Value(characterId),
                side: side,
                key: entry.key,
                value: Value(clamp01(entry.value)),
                baseline: Value(baseline[entry.key] ?? 0.5),
                hitCount: Value(hitCount),
                updatedAt: Value(at),
              ),
            );
      }
    }

    await writeSide('user', traits.user, kDefaultUserBaseline);
    await writeSide('self', traits.self, kDefaultSelfBaseline);
  }

  // -------------------------------------------------------------------------
  // 召回统计（v1 只统计）
  // -------------------------------------------------------------------------

  Future<void> recordInjected(
    String characterId,
    List<RecallItem> items, {
    DateTime? now,
  }) async {
    if (items.isEmpty) return;
    final at = now ?? DateTime.now();
    for (final item in items) {
      final row = await (db.select(db.memoryRecallStats)
            ..where(
              (t) =>
                  t.kind.equals(item.kind) &
                  t.memoryId.equals(item.id) &
                  t.characterId.equals(characterId),
            ))
          .getSingleOrNull();
      final injected = (row?.injected ?? 0) + 1;
      final used = row?.used ?? 0;
      final ignored = row?.ignored ?? 0;
      final usefulness = (used + 1) / (injected + 1);
      await db.into(db.memoryRecallStats).insertOnConflictUpdate(
            MemoryRecallStatsCompanion.insert(
              kind: item.kind,
              memoryId: item.id,
              characterId: Value(characterId),
              injected: Value(injected),
              used: Value(used),
              ignored: Value(ignored),
              usefulness: Value(clamp01(usefulness)),
              updatedAt: Value(at),
            ),
          );
    }
  }

  Future<void> recordUsed(
    String characterId,
    List<String> ids, {
    DateTime? now,
  }) async {
    if (ids.isEmpty) return;
    final at = now ?? DateTime.now();
    for (final id in ids) {
      final rows = await (db.select(db.memoryRecallStats)
            ..where(
              (t) => t.memoryId.equals(id) & t.characterId.equals(characterId),
            ))
          .get();
      for (final row in rows) {
        final used = row.used + 1;
        final usefulness = (used + 1) / (row.injected + 1);
        await (db.update(db.memoryRecallStats)
              ..where(
                (t) =>
                    t.kind.equals(row.kind) &
                    t.memoryId.equals(id) &
                    t.characterId.equals(characterId),
              ))
            .write(
          MemoryRecallStatsCompanion(
            used: Value(used),
            usefulness: Value(clamp01(usefulness)),
            updatedAt: Value(at),
          ),
        );
      }
    }
  }

  /// 某一轮之后的「用上了没有」：assistant 文本里出现命中词就算用上。
  Future<void> recordUsageFromReply(
    String characterId,
    Map<String, List<String>> termsById,
    String assistantText, {
    DateTime? now,
  }) async {
    if (termsById.isEmpty || assistantText.trim().isEmpty) return;
    final usedIds = <String>[];
    for (final entry in termsById.entries) {
      final mentioned = entry.value.any(
        (term) => term.length >= 2 && assistantText.contains(term),
      );
      if (mentioned) usedIds.add(entry.key);
    }
    if (usedIds.isEmpty) return;
    await recordUsed(characterId, usedIds, now: now);
    await markFactsUsed(characterId, usedIds);
    await markEpisodesUsed(characterId, usedIds);
  }

  // -------------------------------------------------------------------------
  // 召回候选（旧消息原文）
  // -------------------------------------------------------------------------

  /// 从 `messages` 里取**同一个角色**下的最近原文，供 bigram 召回。
  ///
  /// 通过 `sessions.character_id` 过滤：跨角色绝不召回。
  /// **只取 `user` 角色**（v0.4.5x，对齐 dsh-brain v2.3.1 §3）：助手自己的回复不参与
  /// 「你以前说过」召回——把 assistant 原文当"用户说过的话"注入，等于让模型把自己的
  /// 旧输出当用户事实回灌。原文（含 assistant）仍在 `messages` 里，检索不受影响。
  Future<List<RecallCandidateTurn>> recallCandidates({
    required String characterId,
    String? sessionId,
    int limit = 800,
  }) async {
    if (characterId.trim().isEmpty) return const <RecallCandidateTurn>[];
    final scopedSession = (sessionId ?? '').trim();
    // 默认按「记忆域」召回：传了 sessionId 就只查本会话（不跨对话），
    // 没传才退化为角色级（兼容旧调用）。
    final sql = scopedSession.isEmpty
        ? 'SELECT m.id, m.role, m.content, m.created_at FROM messages m '
            'JOIN sessions s ON s.id = m.session_id '
            'WHERE s.character_id = ?1 AND m.role = \'user\' '
            'ORDER BY m.created_at DESC LIMIT ?2'
        : 'SELECT m.id, m.role, m.content, m.created_at FROM messages m '
            'JOIN sessions s ON s.id = m.session_id '
            'WHERE s.character_id = ?1 AND m.session_id = ?3 '
            'AND m.role = \'user\' '
            'ORDER BY m.created_at DESC LIMIT ?2';
    final rows = await db.customSelect(
      sql,
      variables: <Variable<Object>>[
        Variable<String>(characterId),
        Variable<int>(limit),
        if (scopedSession.isNotEmpty) Variable<String>(scopedSession),
      ],
      readsFrom: <ResultSetImplementation>{db.messages, db.sessions},
    ).get();
    if (rows.isEmpty) return const <RecallCandidateTurn>[];

    final stats = await (db.select(db.memoryRecallStats)
          ..where(
            (t) =>
                t.kind.equals('turn') &
                t.characterId.equals(characterId),
          ))
        .get();
    final usedById = <String, int>{
      for (final stat in stats) stat.memoryId: stat.used,
    };

    final result = <RecallCandidateTurn>[];
    for (final row in rows) {
      final content = row.read<String>('content');
      final role = row.read<String>('role');
      if (role != 'user' && role != 'assistant') continue;
      final text = messageText(content);
      if (text.isEmpty) continue;
      result.add(
        RecallCandidateTurn(
          messageId: row.read<String>('id'),
          role: role,
          text: text,
          createdAt: _secondsToDate(row.read<int>('created_at')),
          useCount: usedById[row.read<String>('id')] ?? 0,
        ),
      );
    }
    return result;
  }

  static DateTime _secondsToDate(int? seconds) => seconds == null
      ? DateTime.fromMillisecondsSinceEpoch(0)
      : DateTime.fromMillisecondsSinceEpoch(seconds * 1000);

  /// 直接从消息内容里取正文（只取 text 块，跳过思考/搜索/附件）。
  static String messageText(String? content) {
    final blocks = blk.decodeBlocks(content);
    final parts = <String>[];
    for (final block in blocks) {
      if (block.type == blk.BlockType.text && block.plainText.isNotEmpty) {
        parts.add(block.plainText);
      }
    }
    return parts.join('\n').trim();
  }

  // -------------------------------------------------------------------------
  // 设置页：统计 / 清空 / 合并
  // -------------------------------------------------------------------------

  /// 统计。[characterId] 为空时统计全部角色。
  Future<BrainStats> stats({String? characterId}) async {
    final scoped = characterId != null && characterId.trim().isNotEmpty;
    final factQuery = db.select(db.memoryFacts);
    if (scoped) {
      factQuery.where((t) => t.characterId.equals(characterId));
    }
    final facts = await factQuery.get();
    final episodeQuery = db.select(db.memoryEpisodes);
    if (scoped) {
      episodeQuery.where((t) => t.characterId.equals(characterId));
    }
    final episodes = await episodeQuery.get();
    final moodRow = scoped ? await mood(characterId!) : null;
    var turnCount = 0;
    for (final episode in episodes) {
      // 生成列叫 `turnIdsJson`（纯文本 JSON），解析失败按 0 计。
      try {
        final decoded = jsonDecode(episode.turnIdsJson);
        if (decoded is List) turnCount += decoded.length;
      } catch (_) {
        // 坏数据不影响统计。
      }
    }
    return BrainStats(
      userFacts: facts.where((row) => row.side == 'user').length,
      selfFacts: facts.where((row) => row.side == 'self').length,
      episodes: episodes.length,
      moodName: moodRow?.name ?? '',
      consolidatedTurns: turnCount,
    );
  }

  /// 「清空记忆数据」：只清大脑表，不动 sessions / messages（原文全部保留）。
  ///
  /// [characterId] 为空时清**全部角色**（设置页会给二次确认）；
  /// 指定角色时只清那一个角色，别的角色一点不动。
  ///
  /// v0.4.53（对齐 dsh-brain v2.3.1 §1 reset）：连**实体层、表意识槽位、角色定义**一起清。
  /// 以前只清 facts/episodes/recall/mood/persona，于是重置之后患者档案、焦点槽位、
  /// 模型写的「我是谁」都还在，还会继续被注入。原文（messages）仍然一条不删。
  ///
  /// 注意：**角色卡本身（卡名/用户写的人设）保留**，只清模型写的 `definition*` 与版本历史——
  /// 卡是用户资产，清空记忆不该把卡一起删掉。
  Future<void> clearAll({String? characterId}) async {
    final scoped = characterId != null && characterId.trim().isNotEmpty;
    await db.transaction(() async {
      if (!scoped) {
        await db.delete(db.memoryFacts).go();
        await db.delete(db.memoryEpisodes).go();
        await db.delete(db.memoryRecallStats).go();
        await db.delete(db.moodStates).go();
        await db.delete(db.moodHistory).go();
        await db.delete(db.personaTraitRows).go();
        // 实体层：档案 / 要点 / 轮次关联（原文仍在 messages）。
        await db.delete(db.entityFacts).go();
        await db.delete(db.entityTurns).go();
        await db.delete(db.entities).go();
        // 表意识槽位（「眼下在说谁」）。
        await db.delete(db.brainWmState).go();
        // 角色定义与版本历史（「我是谁」）：只清**模型写的那层**，保留角色卡本身
        // （卡名/人设是用户资产；重置记忆不该把卡一起删掉）。
        await db.delete(db.characterVersions).go();
        await db.update(db.characters).write(
              const CharactersCompanion(
                definition: Value(''),
                definitionVersion: Value(0),
                definitionSource: Value(''),
                definitionEvidence: Value(0),
              ),
            );
        // v2.3.5：U 层是**设备级**用户隐私（姓名/过敏/紧急联系人），"忘掉一切"必须连它一起清；
        // 按角色清空时不删（它是全设备共享的，不属于某一角色）。
        await db.delete(db.userProfiles).go();
        // v2.3.6：能力档案 K + 护栏日志也是"关于这个人的数据"（用户级），全量清空一并清掉。
        await db.delete(db.userCompetences).go();
        await db.delete(db.guardrailLogs).go();
        return;
      }
      await (db.delete(db.memoryFacts)
            ..where((t) => t.characterId.equals(characterId)))
          .go();
      await (db.delete(db.memoryEpisodes)
            ..where((t) => t.characterId.equals(characterId)))
          .go();
      await (db.delete(db.memoryRecallStats)
            ..where((t) => t.characterId.equals(characterId)))
          .go();
      await (db.delete(db.moodStates)
            ..where((t) => t.characterId.equals(characterId)))
          .go();
      await (db.delete(db.moodHistory)
            ..where((t) => t.characterId.equals(characterId)))
          .go();
      await (db.delete(db.personaTraitRows)
            ..where((t) => t.characterId.equals(characterId)))
          .go();
      // 实体层（先删子表再删档案，避免留下悬空要点/关联）。
      await (db.delete(db.entityFacts)
            ..where((t) => t.characterId.equals(characterId)))
          .go();
      await (db.delete(db.entityTurns)
            ..where((t) => t.characterId.equals(characterId)))
          .go();
      await (db.delete(db.entities)
            ..where((t) => t.characterId.equals(characterId)))
          .go();
      await (db.delete(db.brainWmState)
            ..where((t) => t.characterId.equals(characterId)))
          .go();
      await (db.delete(db.characterVersions)
            ..where((t) => t.characterId.equals(characterId)))
          .go();
      // 同上：只清模型写的定义，保留该角色卡。
      await (db.update(db.characters)
            ..where((t) => t.id.equals(characterId)))
          .write(
        const CharactersCompanion(
          definition: Value(''),
          definitionVersion: Value(0),
          definitionSource: Value(''),
          definitionEvidence: Value(0),
        ),
      );
    });
  }

  /// 把 [fromCharacterId] 的记忆并进 [toCharacterId]（角色卡合并用）。
  ///
  /// - 事实按相似度去重后合并（`mergeFacts`）；
  /// - episode / 召回统计 / 情绪轨迹直接改绑（并集）；
  /// - 情绪状态：目标没有才继承，有就以目标为准（避免两段情绪互相覆盖）；
  /// - 人格：目标缺的键才从源补；
  /// - 最后删掉源角色的所有记忆行（源卡随后由 `CharacterService` 删除）。
  Future<void> mergeIntoCharacter({
    required String fromCharacterId,
    required String toCharacterId,
  }) async {
    if (fromCharacterId.trim().isEmpty ||
        toCharacterId.trim().isEmpty ||
        fromCharacterId == toCharacterId) {
      return;
    }
    // 1) 事实：按 side 合并去重。
    for (final side in <String>['user', 'self']) {
      final facts = await factsOf(side, characterId: fromCharacterId);
      if (facts.isEmpty) continue;
      await mergeFacts(
        side,
        <FactCandidate>[
          for (final fact in facts)
            FactCandidate(text: fact.text, kind: side, weight: fact.weight),
        ],
        characterId: toCharacterId,
      );
    }
    await (db.delete(db.memoryFacts)
          ..where((t) => t.characterId.equals(fromCharacterId)))
        .go();

    // 2) episode / 召回统计 / 情绪轨迹：改绑成目标角色。
    await (db.update(db.memoryEpisodes)
          ..where((t) => t.characterId.equals(fromCharacterId)))
        .write(MemoryEpisodesCompanion(characterId: Value(toCharacterId)));
    await (db.update(db.memoryRecallStats)
          ..where((t) => t.characterId.equals(fromCharacterId)))
        .write(MemoryRecallStatsCompanion(characterId: Value(toCharacterId)));
    await (db.update(db.moodHistory)
          ..where((t) => t.characterId.equals(fromCharacterId)))
        .write(MoodHistoryCompanion(characterId: Value(toCharacterId)));

    // 3) 情绪状态：目标没有才继承。
    final targetMood = await mood(toCharacterId);
    if (targetMood == null) {
      final sourceMood = await mood(fromCharacterId);
      if (sourceMood != null) {
        await db.into(db.moodStates).insertOnConflictUpdate(
              MoodStatesCompanion.insert(
                characterId: toCharacterId,
                name: Value(sourceMood.name),
                valence: Value(sourceMood.valence),
                affection: Value(sourceMood.affection),
                energy: Value(sourceMood.energy),
                updatedAt: Value(sourceMood.updatedAt ?? DateTime.now()),
              ),
            );
      }
    }
    await (db.delete(db.moodStates)
          ..where((t) => t.characterId.equals(fromCharacterId)))
        .go();

    // 4) 人格：目标缺的键才补。
    final sourceTraits = await (db.select(db.personaTraitRows)
          ..where((t) => t.characterId.equals(fromCharacterId)))
        .get();
    final targetKeys = <String>{
      for (final row in await (db.select(db.personaTraitRows)
            ..where((t) => t.characterId.equals(toCharacterId)))
          .get())
        '${row.side}/${row.key}',
    };
    for (final row in sourceTraits) {
      if (targetKeys.contains('${row.side}/${row.key}')) continue;
      await db.into(db.personaTraitRows).insertOnConflictUpdate(
            PersonaTraitRowsCompanion.insert(
              characterId: Value(toCharacterId),
              side: row.side,
              key: row.key,
              value: Value(row.value),
              baseline: Value(row.baseline),
              hitCount: Value(row.hitCount),
              updatedAt: Value(row.updatedAt),
            ),
          );
    }
    await (db.delete(db.personaTraitRows)
          ..where((t) => t.characterId.equals(fromCharacterId)))
        .go();
  }
}
