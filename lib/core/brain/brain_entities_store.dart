/// App 内实体层的**存储与检索**（v0.4.35，对应 dsh-brain 的 `createEntityStore`）。
///
/// 纯规则抽取在 `brain_entities.dart`（无 DB）；这里负责落库、关联原文、表意识槽位、
/// 激活扩散，以及"这一轮在说谁"的解析。
///
/// 隔离：所有查询都带 `characterId`——App 里一张角色卡 = 一个记忆域，实体不跨卡。
library;

import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../db/database.dart';
import 'brain_entities.dart';

/// 一条要入库的消息（来自 chat 层的 user/assistant 文本）。
class IngestMessage {
  const IngestMessage({
    required this.messageId,
    required this.userText,
    this.assistantText = '',
    required this.at,
  });

  final String messageId;
  final String userText;
  final String assistantText;
  final DateTime at;
}

/// 一轮"在说谁"的解析结果。
typedef EntityResolution = ({
  List<EntityProfileView> profiles,
  bool viaFocus,
  List<EntityRelatedView> related,
});

/// 指代词：只有出现这些词，才允许用「本会话焦点」兜底（换对象又没点名时宁可空着）。
final RegExp _anaphorPattern = RegExp(r'他|她|它|这位|那位|这个|那个|该患者|该客户|此对象');

/// ASCII 名字的词边界检查（中文没有空格，只能对 ASCII 做边界）。
bool _mentionBoundaryOk(String text, String name) {
  final index = text.indexOf(name);
  if (index < 0) return false;
  final ascii = RegExp(r'[A-Za-z0-9]');
  final first = name[0];
  final last = name[name.length - 1];
  if (ascii.hasMatch(first) && index > 0 && ascii.hasMatch(text[index - 1])) {
    return false;
  }
  final after = index + name.length;
  if (ascii.hasMatch(last) &&
      after < text.length &&
      ascii.hasMatch(text[after])) {
    return false;
  }
  return true;
}

class BrainEntityStore {
  BrainEntityStore(this._db);

  final AppDatabase _db;

  static const _uuid = Uuid();

  /// v0.4.66：按角色缓存实体列表 +「首字 → 实体」索引。
  ///
  /// 之前每轮 `resolveMentions` 都全表扫一遍；实体被导入污染到上千条后，
  /// 每轮聊天都要做几千次 `text.contains`。这里缓存索引，按文本里出现的首字取候选。
  final Map<String, List<EntityRow>> _listCache = <String, List<EntityRow>>{};
  final Map<String, Map<String, List<EntityRow>>> _mentionIndex =
      <String, Map<String, List<EntityRow>>>{};

  void _invalidate(String characterId) {
    _listCache.remove(characterId);
    _mentionIndex.remove(characterId);
  }

  // -------------------------------------------------------------------------
  // 读
  // -------------------------------------------------------------------------

  /// 列出一张角色卡下的实体。`limit == null` 表示**不截断**（匹配/查重用；
  /// 以前写死 500，实体一多就静默失效）。
  Future<List<EntityRow>> listForCharacter(
    String characterId, {
    int? limit,
  }) async {
    if (limit == null) {
      final cached = _listCache[characterId];
      if (cached != null) return cached;
    }
    final query = _db.select(_db.entities)
      ..where((t) => t.characterId.equals(characterId))
      ..orderBy(<OrderClauseGenerator<$EntitiesTable>>[
        (t) => OrderingTerm.desc(t.updatedAt),
      ]);
    if (limit != null) query.limit(limit);
    final rows = await query.get();
    if (limit == null) _listCache[characterId] = rows;
    return rows;
  }

  Future<Map<String, List<EntityRow>>> _indexFor(String characterId) async {
    final cached = _mentionIndex[characterId];
    if (cached != null) return cached;
    final index = <String, List<EntityRow>>{};
    for (final row in await listForCharacter(characterId)) {
      final names = <String>[row.name, ..._decodeAliases(row.aliasesJson)];
      for (final name in names) {
        if (name.length < 2 || !isAcceptableName(name)) continue;
        final key = String.fromCharCode(name.runes.first);
        index.putIfAbsent(key, () => <EntityRow>[]).add(row);
      }
    }
    _mentionIndex[characterId] = index;
    return index;
  }

  Future<EntityRow?> findByName(String characterId, String name) async {
    final target = normalizeEntityName(name);
    if (target.isEmpty) return null;
    for (final row in await listForCharacter(characterId)) {
      if (normalizeEntityName(row.name) == target) return row;
      for (final alias in _decodeAliases(row.aliasesJson)) {
        if (normalizeEntityName(alias) == target) return row;
      }
    }
    return null;
  }

  /// 本轮文本里出现的已知对象（长名优先）。
  ///
  /// v0.4.53 对齐 dsh-brain v2.3.1：扫全表（不再 500 条窗口）；名字必须过统一白名单；
  /// ASCII 名字要求左右不是字母数字（`Tom` 不再命中 `Tomcat`）。
  Future<List<EntityRow>> resolveMentions(
    String characterId,
    String text, {
    int limit = 2,
    String? sessionId,
  }) async {
    if (text.trim().isEmpty) return const <EntityRow>[];
    final scopedSession = (sessionId ?? '').trim();
    final hits = <({EntityRow entity, int length})>[];
    final index = await _indexFor(characterId);
    final seen = <String>{};
    for (final rune in text.runes) {
      final List<EntityRow>? candidates = index[String.fromCharCode(rune)];
      if (candidates == null) continue;
      for (final row in candidates) {
        if (!seen.add(row.id)) continue;
        // v2.3.3：匿名病例只在**它自己的会话**里可见。跨会话即使说了同样的症状，
        // 也不能把上一场对话的病例当成"这个人"（设计上不做跨会话病例匹配）。
        if (row.kind == 'case' &&
            scopedSession.isNotEmpty &&
            (row.sessionId ?? '').trim() != scopedSession) {
          continue;
        }
        final names = <String>[
          row.name,
          ..._decodeAliases(row.aliasesJson),
        ].where((name) => name.length >= 2 && isAcceptableName(name));
        for (final name in names) {
          if (_mentionBoundaryOk(text, name)) {
            hits.add((entity: row, length: name.length));
            break;
          }
        }
      }
    }
    hits.sort((left, right) => right.length.compareTo(left.length));
    return hits.take(limit).map((hit) => hit.entity).toList(growable: false);
  }

  /// 跟这些对象一起出现过的其他对象（同一段对话里共同出现 = 有牵连）。
  Future<List<EntityRelatedView>> related(
    String characterId,
    List<String> activeIds, {
    int limit = 3,
  }) async {
    if (activeIds.isEmpty) return const <EntityRelatedView>[];
    final active = activeIds.toSet().toList(growable: false);
    final mine =
        await (_db.select(_db.entityTurns)..where(
              (t) =>
                  t.characterId.equals(characterId) & t.entityId.isIn(active),
            ))
            .get();
    final messageIds = mine.map((row) => row.messageId).toSet().toList();
    if (messageIds.isEmpty) return const <EntityRelatedView>[];
    final others =
        await (_db.select(_db.entityTurns)..where(
              (t) =>
                  t.characterId.equals(characterId) &
                  t.messageId.isIn(messageIds) &
                  t.entityId.isNotIn(active),
            ))
            .get();
    final counts = <String, int>{};
    for (final row in others) {
      counts[row.entityId] = (counts[row.entityId] ?? 0) + 1;
    }
    final sorted = counts.entries.toList()
      ..sort((left, right) => right.value.compareTo(left.value));
    final result = <EntityRelatedView>[];
    for (final entry in sorted.take(limit)) {
      final entity = await (_db.select(
        _db.entities,
      )..where((t) => t.id.equals(entry.key))).getSingleOrNull();
      if (entity == null) continue;
      result.add(
        EntityRelatedView(name: entity.name, reason: '和当前对象在同一段对话里出现过'),
      );
    }
    return result;
  }

  Future<EntityProfileView?> profile({
    required String characterId,
    required String entityId,
    int factLimit = 6,
    int turnLimit = 3,
  }) async {
    final entity = await (_db.select(
      _db.entities,
    )..where((t) => t.id.equals(entityId))).getSingleOrNull();
    if (entity == null || entity.characterId != characterId) return null;
    final facts =
        await (_db.select(_db.entityFacts)
              ..where((t) => t.entityId.equals(entityId))
              ..orderBy(<OrderClauseGenerator<$EntityFactsTable>>[
                (t) => OrderingTerm.desc(t.createdAt),
              ])
              ..limit(factLimit))
            .get();
    final turns =
        await (_db.select(_db.entityTurns)
              ..where((t) => t.entityId.equals(entityId))
              ..orderBy(<OrderClauseGenerator<$EntityTurnsTable>>[
                (t) => OrderingTerm.desc(t.at),
              ])
              ..limit(turnLimit))
            .get();
    return EntityProfileView(
      name: entity.name,
      kind: entity.kind,
      kindLabel: kindLabelOf(entity.kind),
      facts: <EntityFactView>[
        for (final row in facts)
          EntityFactView(
            kind: row.kind,
            text: row.factText,
            at: _iso(row.createdAt),
          ),
      ],
      turns: <EntityTurnView>[
        for (final row in turns)
          EntityTurnView(text: row.snippet, at: _iso(row.at)),
      ],
    );
  }

  // -------------------------------------------------------------------------
  // 写（幂等）
  // -------------------------------------------------------------------------

  Future<EntityRow> upsert({
    required String characterId,
    required String kind,
    required String name,
  }) async {
    final clean = name.trim();
    final existing = await findByName(characterId, clean);
    final now = DateTime.now();
    if (existing != null) {
      await (_db.update(
        _db.entities,
      )..where((t) => t.id.equals(existing.id))).write(
        EntitiesCompanion(updatedAt: Value(now), lastSeenAt: Value(now)),
      );
      _invalidate(characterId);
      return existing;
    }
    final row = EntityRow(
      id: _uuid.v4(),
      characterId: characterId,
      kind: kind.trim().isEmpty ? 'person' : kind.trim(),
      name: clean,
      aliasesJson: '[]',
      createdAt: now,
      updatedAt: now,
      lastSeenAt: now,
    );
    await _db.into(_db.entities).insert(row);
    _invalidate(characterId);
    return row;
  }

  // -------------------------------------------------------------------------
  // v2.3.3：匿名病例（没有名字时按「症状 + 患者语境」建的本会话对象）
  // -------------------------------------------------------------------------

  /// 本会话最近建的一个匿名病例（没有就 null）。
  ///
  /// `kind='case' AND session_id=本会话`：同名症状在不同会话**不会**被复用成
  /// 同一个病例（没有名字就没有跨会话身份）。
  Future<EntityRow?> sessionCase(String characterId, String sessionId) async {
    final key = sessionId.trim();
    if (key.isEmpty) return null;
    return (_db.select(_db.entities)
          ..where(
            (t) =>
                t.characterId.equals(characterId) &
                t.kind.equals('case') &
                t.sessionId.equals(key),
          )
          ..orderBy(<OrderClauseGenerator<$EntitiesTable>>[
            (t) => OrderingTerm.desc(t.updatedAt),
          ])
          ..limit(1))
        .getSingleOrNull();
  }

  /// 本会话「眼下在说」的匿名病例（**焦点里的 case**；没有就 null）。
  ///
  /// 注意不是「最近创建的那个」：换人后焦点会切走，升级后焦点会切到具名实体。
  Future<EntityRow?> currentCase(
    String characterId,
    String sessionId, {
    Duration ttl = const Duration(minutes: 30),
  }) async {
    for (final entity in await focusEntities(
      characterId,
      sessionId,
      ttl: ttl,
    )) {
      if (entity.kind == 'case') return entity;
    }
    return null;
  }

  /// 建一个匿名病例（`kind='case'`、名字=症状锚、`sessionId`=本会话），并把焦点切到它。
  Future<EntityRow?> _createCase({
    required String characterId,
    required String sessionId,
    required String anchor,
  }) async {
    final key = sessionId.trim();
    final cleanAnchor = flattenText(anchor, maxChars: 24);
    if (key.isEmpty || cleanAnchor.isEmpty) return null;
    final now = DateTime.now();
    final row = EntityRow(
      id: _uuid.v4(),
      characterId: characterId,
      kind: 'case',
      name: cleanAnchor,
      aliasesJson: '[]',
      sessionId: key,
      createdAt: now,
      updatedAt: now,
      lastSeenAt: now,
    );
    await _db.into(_db.entities).insert(row);
    _invalidate(characterId);
    // 建出来就记为「眼下在说谁」：下一轮「他/这个」才能接回本病例。
    await rememberFocus(characterId, key, <String>[row.id]);
    return row;
  }

  /// 确保本会话有「当前病例」：没有就按锚建；显式换人（另一个/换个…）就再建一个。
  Future<EntityRow?> ensureSessionCase({
    required String characterId,
    required String sessionId,
    required String anchor,
    bool switched = false,
  }) async {
    final key = sessionId.trim();
    if (key.isEmpty) return null;
    final existing = await sessionCase(characterId, key);
    if (existing == null) {
      return _createCase(
        characterId: characterId,
        sessionId: key,
        anchor: anchor,
      );
    }
    if (!switched) {
      final now = DateTime.now();
      await (_db.update(
        _db.entities,
      )..where((t) => t.id.equals(existing.id))).write(
        EntitiesCompanion(updatedAt: Value(now), lastSeenAt: Value(now)),
      );
      _invalidate(characterId);
      return existing;
    }
    return _createCase(
      characterId: characterId,
      sessionId: key,
      anchor: anchor,
    );
  }

  /// 后来知道了名字：把本会话匿名病例的轮次/要点**整体迁移**到具名实体，
  /// 删掉病例，焦点切到具名实体。
  ///
  /// - 轮次：`entity_turns` 主键是 `(entityId, messageId)`，`insertOrIgnore` 天然去重；
  /// - 要点：同文本不重复搬（目标已有同文本 → 直接删源）；
  /// - 其它会话/其它病例完全不动（不猜测）。
  ///
  /// @returns 迁移的关联条数（轮次 + 要点）。
  Future<int> upgradeCaseToEntity({
    required String characterId,
    required String caseId,
    required String entityId,
  }) async {
    if (caseId == entityId) return 0;
    var moved = 0;
    await _db.transaction(() async {
      final caseEntity = await (_db.select(
        _db.entities,
      )..where((t) => t.id.equals(caseId))).getSingleOrNull();
      if (caseEntity == null ||
          caseEntity.characterId != characterId ||
          caseEntity.kind != 'case') {
        return;
      }
      final target = await (_db.select(
        _db.entities,
      )..where((t) => t.id.equals(entityId))).getSingleOrNull();
      if (target == null || target.characterId != characterId) return;

      // 轮次：先搬到目标（重复的自然忽略），再删病例的。
      final turns = await (_db.select(
        _db.entityTurns,
      )..where((t) => t.entityId.equals(caseId))).get();
      for (final turn in turns) {
        await _db
            .into(_db.entityTurns)
            .insert(
              EntityTurnRow(
                characterId: characterId,
                entityId: entityId,
                messageId: turn.messageId,
                snippet: turn.snippet,
                at: turn.at,
              ),
              mode: InsertMode.insertOrIgnore,
            );
        moved += 1;
      }
      await (_db.delete(
        _db.entityTurns,
      )..where((t) => t.entityId.equals(caseId))).go();

      // 要点：同文本去重后改挂到具名实体。
      final targetTexts = <String>{
        for (final row in await (_db.select(
          _db.entityFacts,
        )..where((t) => t.entityId.equals(entityId))).get())
          row.factText,
      };
      final facts = await (_db.select(
        _db.entityFacts,
      )..where((t) => t.entityId.equals(caseId))).get();
      for (final fact in facts) {
        if (targetTexts.contains(fact.factText)) {
          await (_db.delete(
            _db.entityFacts,
          )..where((t) => t.id.equals(fact.id))).go();
          continue;
        }
        await (_db.update(
          _db.entityFacts,
        )..where((t) => t.id.equals(fact.id))).write(
          EntityFactsCompanion(
            entityId: Value(entityId),
            characterId: Value(characterId),
          ),
        );
        targetTexts.add(fact.factText);
        moved += 1;
      }
      await (_db.delete(
        _db.entityFacts,
      )..where((t) => t.entityId.equals(caseId))).go();

      await (_db.delete(_db.entities)..where((t) => t.id.equals(caseId))).go();
      final now = DateTime.now();
      await (_db.update(
        _db.entities,
      )..where((t) => t.id.equals(entityId))).write(
        EntitiesCompanion(updatedAt: Value(now), lastSeenAt: Value(now)),
      );
      // 知道了名字：焦点改指具名对象（旧病例不再是「当前对象」）。
      final caseSessionId = caseEntity.sessionId;
      if (caseSessionId != null && caseSessionId.trim().isNotEmpty) {
        await rememberFocus(characterId, caseSessionId, <String>[entityId]);
      }
    });
    _invalidate(characterId);
    return moved;
  }

  Future<void> linkTurn({
    required String characterId,
    required String entityId,
    required String messageId,
    required DateTime at,
    String snippet = '',
  }) async {
    await _db
        .into(_db.entityTurns)
        .insert(
          EntityTurnRow(
            characterId: characterId,
            entityId: entityId,
            messageId: messageId,
            snippet: flattenText(snippet, maxChars: 80),
            at: at,
          ),
          mode: InsertMode.insertOrIgnore,
        );
  }

  /// 加一条要点（同文本去重；白名单外的 kind 落「备注」）。
  Future<bool> addFact({
    required String characterId,
    required String entityId,
    required String kind,
    required String text,
    DateTime? at,
  }) async {
    final value = flattenText(text, maxChars: 120);
    if (value.isEmpty) return false;
    final existing =
        await (_db.select(_db.entityFacts)
              ..where(
                (t) => t.entityId.equals(entityId) & t.factText.equals(value),
              )
              ..limit(1))
            .getSingleOrNull();
    if (existing != null) return false;
    await _db
        .into(_db.entityFacts)
        .insert(
          EntityFactRow(
            id: _uuid.v4(),
            characterId: characterId,
            entityId: entityId,
            kind: kEntityFactKinds.contains(kind) ? kind : '备注',
            factText: value,
            createdAt: at ?? DateTime.now(),
          ),
        );
    return true;
  }

  /// 睡眠期结构化巩固：把模型抽出的字段写进档案（只认已知对象，同文本去重）。
  Future<int> applyExtraction({
    required String characterId,
    required String name,
    required List<ExtractedFact> facts,
  }) async {
    final entity = await findByName(characterId, name);
    if (entity == null) return 0;
    var created = 0;
    for (final fact in facts) {
      final ok = await addFact(
        characterId: characterId,
        entityId: entity.id,
        kind: fact.kind,
        text: fact.text,
      );
      if (ok) created += 1;
    }
    return created;
  }

  // -------------------------------------------------------------------------
  // 表意识槽位（"眼下在说谁"）
  // -------------------------------------------------------------------------

  Future<void> rememberFocus(
    String characterId,
    String sessionId,
    List<String> ids,
  ) async {
    final now = DateTime.now();
    final clean = ids
        .where((id) => id.isNotEmpty)
        .take(3)
        .toList(growable: false);
    await _db
        .into(_db.brainWmState)
        .insertOnConflictUpdate(
          BrainWmStateRow(
            characterId: characterId,
            sessionId: sessionId,
            dataJson: jsonEncode(<String, Object?>{
              'ids': clean,
              'at': now.toIso8601String(),
            }),
            updatedAt: now,
          ),
        );
  }

  Future<List<EntityRow>> focusEntities(
    String characterId,
    String sessionId, {
    Duration ttl = const Duration(minutes: 30),
  }) async {
    // 非正 TTL 表示"焦点一律不算数"（等价于关闭槽位）。
    if (ttl <= Duration.zero) return const <EntityRow>[];
    final row = await (_db.select(
      _db.brainWmState,
    )..where((t) => t.sessionId.equals(sessionId))).getSingleOrNull();
    if (row == null || row.characterId != characterId) {
      return const <EntityRow>[];
    }
    final decoded = _decodeJson(row.dataJson);
    if (decoded == null) return const <EntityRow>[];
    final ids = (decoded['ids'] as List?)?.cast<String>() ?? const <String>[];
    final at = DateTime.tryParse(decoded['at']?.toString() ?? '');
    if (at == null || DateTime.now().difference(at) > ttl) {
      return const <EntityRow>[];
    }
    final result = <EntityRow>[];
    for (final id in ids) {
      final entity = await (_db.select(
        _db.entities,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (entity != null) result.add(entity);
    }
    return result;
  }

  /// 本轮「在说谁」的完整解析：点名优先 → 病例锚 → 焦点兜底 → 相关对象（激活扩散）。
  ///
  /// v2.3.3 顺序：本轮点了名就用点名的（本会话已有匿名病例则并入具名对象）；
  /// 没点名先看「病例锚」（有症状+患者语境就建/继续病例），再看指代词接回当前病例；
  /// 没有病例才退回历史焦点；没有锚、没有名字、没有指代 → 什么都不注入。
  Future<EntityResolution> resolveForTurn({
    required String characterId,
    required String sessionId,
    required String text,
    int limit = 2,
    int factLimit = 6,
    int turnLimit = 3,
    Duration ttl = const Duration(minutes: 30),
    bool spread = true,
    bool caseAnchorEnabled = true,
    List<String> caseSymptomTerms = kCaseSymptomTerms,
  }) async {
    var entities = await resolveMentions(
      characterId,
      text,
      limit: limit,
      sessionId: sessionId,
    );
    var viaFocus = false;
    if (entities.isNotEmpty) {
      await rememberFocus(
        characterId,
        sessionId,
        entities.map((entity) => entity.id).toList(growable: false),
      );
      // v2.3.3：本会话已有匿名病例、本轮却点了名 → 把病例并进具名对象。
      EntityRow? named;
      for (final entity in entities) {
        if (entity.kind != 'case') {
          named = entity;
          break;
        }
      }
      if (named != null) {
        final existingCase = await sessionCase(characterId, sessionId);
        if (existingCase != null) {
          await upgradeCaseToEntity(
            characterId: characterId,
            caseId: existingCase.id,
            entityId: named.id,
          );
        }
      }
    } else {
      final hasAnaphor = _anaphorPattern.hasMatch(text);
      EntityRow? caseEntity;
      if (caseAnchorEnabled) {
        final anchor = extractCaseAnchor(text, symptomTerms: caseSymptomTerms);
        if (anchor != null) {
          caseEntity = await ensureSessionCase(
            characterId: characterId,
            sessionId: sessionId,
            anchor: anchor.anchor,
            switched: anchor.switched,
          );
        }
      }
      if (caseEntity == null && hasAnaphor) {
        // 没锚点但用了「他/这个」：接回焦点里的**当前病例**。
        caseEntity = await currentCase(characterId, sessionId, ttl: ttl);
      }
      if (caseEntity != null) {
        entities = <EntityRow>[caseEntity];
        viaFocus = true;
      } else if (hasAnaphor) {
        // 没有病例时才退回历史焦点（v2.3.1 的指代继承）。
        entities = await focusEntities(characterId, sessionId, ttl: ttl);
        viaFocus = entities.isNotEmpty;
      }
    }
    final profiles = <EntityProfileView>[];
    for (final entity in entities.take(limit)) {
      final view = await profile(
        characterId: characterId,
        entityId: entity.id,
        factLimit: factLimit,
        turnLimit: turnLimit,
      );
      if (view != null) profiles.add(view);
    }
    var relatedViews = const <EntityRelatedView>[];
    if (spread && entities.isNotEmpty) {
      relatedViews = await related(
        characterId,
        entities.map((entity) => entity.id).toList(growable: false),
      );
    }
    return (profiles: profiles, viaFocus: viaFocus, related: relatedViews);
  }

  // -------------------------------------------------------------------------
  // 后台消化：从消息里抽对象 + 建关联
  // -------------------------------------------------------------------------

  /// 两类都挂：
  /// 1. 本轮**新出现**的对象（「患者张三…」）；
  /// 2. 本轮**只提到名字**的既有对象（「张三复诊…」）——这才是"接着上次说"。
  ///
  /// v2.3.3：没有名字也行 —— 「症状锚 + 患者语境」在本会话建**匿名病例**；
  /// 后来出现真名时把病例整体并入具名对象。
  Future<({int created, int links})> ingestMessages({
    required String characterId,
    required String sessionId,
    required List<IngestMessage> messages,
    bool caseAnchorEnabled = true,
    List<String> caseSymptomTerms = kCaseSymptomTerms,
  }) async {
    var created = 0;
    var links = 0;
    for (final message in messages) {
      final combined = '${message.userText}\n${message.assistantText}';
      if (combined.trim().isEmpty) continue;
      final handled = <String>{};
      final named = <EntityRow>[];

      Future<void> handle(EntityRow entity) async {
        if (!handled.add(entity.id)) return;
        links += 1;
        await linkTurn(
          characterId: characterId,
          entityId: entity.id,
          messageId: message.messageId,
          at: message.at,
          snippet: message.userText,
        );
        // v0.4.53：**不再把整句用户原话写成实体要点**（那是「当前对象退化成最近
        // 对话回收站」和「原文 + 聊到：双份注入」的根源）。轮次关联由 linkTurn 负责，
        // 事实只来自结构化抽取（主诉/处方/复诊…）或手工补。
      }

      for (final candidate in extractEntityCandidates(combined)) {
        final before = await findByName(characterId, candidate.name);
        final entity = await upsert(
          characterId: characterId,
          kind: candidate.kind,
          name: candidate.name,
        );
        if (before == null) created += 1;
        if (!named.any((item) => item.id == entity.id)) named.add(entity);
        await handle(entity);
      }
      for (final entity in await resolveMentions(
        characterId,
        combined,
        limit: 5,
        sessionId: sessionId,
      )) {
        if (!named.any((item) => item.id == entity.id)) named.add(entity);
        await handle(entity);
      }

      // v2.3.3：没有名字也行 —— 患者语境 + 症状 → 本会话匿名病例。
      if (!caseAnchorEnabled) continue;
      final anchorInfo = extractCaseAnchor(
        message.userText,
        symptomTerms: caseSymptomTerms,
      );
      EntityRow? namedEntity;
      for (final entity in named) {
        if (entity.kind != 'case') {
          namedEntity = entity;
          break;
        }
      }
      if (anchorInfo != null) {
        final caseEntity = await ensureSessionCase(
          characterId: characterId,
          sessionId: sessionId,
          anchor: anchorInfo.anchor,
          switched: anchorInfo.switched,
        );
        if (caseEntity != null) {
          if (namedEntity != null) {
            // 同一轮/同会话里既说了症状又给了名字：病例并入具名对象。
            await upgradeCaseToEntity(
              characterId: characterId,
              caseId: caseEntity.id,
              entityId: namedEntity.id,
            );
          } else {
            await handle(caseEntity);
          }
        }
      } else if (namedEntity != null) {
        // 之前是匿名病例，本轮才给出名字：并入具名对象（轮次/要点一起搬走）。
        final existingCase = await sessionCase(characterId, sessionId);
        if (existingCase != null) {
          await upgradeCaseToEntity(
            characterId: characterId,
            caseId: existingCase.id,
            entityId: namedEntity.id,
          );
        }
      }
    }
    return (created: created, links: links);
  }

  // -------------------------------------------------------------------------
  // 小工具
  // -------------------------------------------------------------------------

  static List<String> _decodeAliases(String raw) {
    final decoded = _decodeJson(raw);
    final list = decoded?['aliases'];
    if (list is List) return list.map((item) => item.toString()).toList();
    // 兼容逗号分隔的老格式
    return raw
        .split(',')
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toList();
  }

  static Map<String, dynamic>? _decodeJson(String raw) {
    if (raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {
      // 不是 JSON：返回 null，由调用方回退
    }
    return null;
  }

  static String? _iso(DateTime? value) => value?.toIso8601String();
}
