/// Keepsake（留声）— App 内「自带大脑」的编排层。
///
/// 三层职责：
/// - 发请求前 `buildInjection`：人格一句 + 情绪一句 + 相关回忆（原文片段/事实/情节），
///   按预算注入 system prompt；同时把命中项记入 `memory_recall_stats`；
/// - 落库后 `observeTurn`：规则抽取事实、每 N 轮生成情节、更新情绪/人格、做召回学习；
/// - 全失败静默：最坏退回普通聊天，不依赖 DSH / 电脑 / 网络。
library;

import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:drift/drift.dart' show OrderingTerm;

import '../db/database.dart';
import '../providers.dart' show databaseProvider;
import 'brain_competence.dart';
import 'brain_store.dart';
import 'brain_entities_store.dart';
import 'brain_types.dart';
import 'fact_extractor.dart';
import 'mood.dart';
import 'persona.dart';
import 'recall.dart';
import 'recall_learning.dart';

/// 本轮注入过的条目（供下一轮归因学习）。
class _PendingInjection {
  const _PendingInjection({
    required this.items,
    required this.terms,
    required this.components,
    required this.scores,
  });

  final List<RecallItem> items;
  final Map<String, List<String>> terms;
  final Map<String, Map<String, double>> components;
  final Map<String, double> scores;
}

/// 大脑编排服务（App 内单机实现）。
class BrainService {
  BrainService(this._db);

  final AppDatabase _db;

  BrainStore get _store => BrainStore(_db);

  /// v2.3.6（P0.6）：能力档案 K + 护栏日志（**用户级**，不按角色卡）。
  CompetenceStore get _competence => CompetenceStore(_db);

  /// 实体层：对象档案 / 关联原文 / 表意识槽位（v0.4.35）。
  ///
  /// v0.4.66：改成惰性单例，让 [BrainEntityStore] 的实体索引缓存能跨轮复用；
  /// 否则每轮都新建一个 store，缓存立刻失效。
  late final BrainEntityStore _entities = BrainEntityStore(_db);

  /// 红线触发词（与 `brain_competence.dart` 的硬安全检查同一口径）：
  /// 「专业规范」里带这些词的行同时当红线参与配伍/法定红线检查。
  static final RegExp _guardrailRedlinePattern = RegExp(
    '(禁止|忌|不能|不可|严禁|禁用|同用|配伍|慎用|不得)',
    unicode: true,
  );

  /// 每个角色上一轮注入的条目。
  final Map<String, _PendingInjection> _pending = <String, _PendingInjection>{};

  /// v2.3.4（P0a）：每个会话**上一轮真正注入**的事实 id（等下一轮确认/否定）。
  ///
  /// 按会话分开记，换会话不会串；每收到一条用户消息就整体消费/清空（同一条不会被连点）。
  final Map<String, List<String>> _pendingFactIds = <String, List<String>>{};

  /// 每个会话最近一轮按用户消息自动判断出的能力域（供下一轮确认/否定归因）。
  final Map<String, String> _pendingCompetenceDomains = <String, String>{};
  final Map<String, String> _pendingCompetenceTexts = <String, String>{};

  /// 每个角色已观察的轮数（决定何时生成 episode）。
  final Map<String, int> _turnCounters = <String, int>{};

  /// v2.3.4：上一轮真正注入的事实 id（会话隔离；测试/调试用）。
  List<String> pendingFactIds(String sessionId) => List<String>.unmodifiable(
    _pendingFactIds[(sessionId).trim()] ?? const <String>[],
  );

  /// 当前用户消息自动判断能力域：显式传入的域优先；否则只在已有档案的域里匹配，
  /// 都不命中回落到 `general`。判断/读库失败也回落到 `general`，不影响对话。
  Future<String> _resolveCompetenceDomain(
    String text, {
    String? explicitDomain,
  }) async {
    final explicit = (explicitDomain ?? '').trim();
    if (explicit.isNotEmpty) return normalizeCompetenceDomain(explicit);
    try {
      final domains = (await _competence.list())
          .map((item) => item.domain)
          .toList(growable: false);
      return inferCompetenceDomain(text, domains).domain;
    } catch (_) {
      return kDefaultCompetenceDomain;
    }
  }

  String _pendingCompetenceDomainOf(String sessionId) {
    final key = sessionId.trim();
    if (key.isEmpty) return kDefaultCompetenceDomain;
    return _pendingCompetenceDomains[key] ?? kDefaultCompetenceDomain;
  }

  /// v2.3.4（P0a）：下一轮用户文本的「确认 / 否定」。
  ///
  /// - 只作用于**上一轮真正注入过的事实**（预览/未注入的不算）；
  /// - 只认句首短确认/否定（`detectFactFeedback`：`对/是的/没错/就是这样` /
  ///   `不对/不是/不是这样/错了/你记错了`，后面必须紧跟标点或结束）；
  /// - 无论是否识别到信号，这轮都把待反馈列表清空（同一条不会被连点）；
  /// - `used/ignored` 的召回归因完全不动（conf 计数与召回学习分离）。
  ///
  /// @returns 实际更新的事实条数。
  Future<int> observeFactFeedback({
    required String sessionId,
    required String text,
  }) async {
    final key = sessionId.trim();
    final ids = _pendingFactIds.remove(key) ?? const <String>[];
    if (ids.isEmpty) return 0;
    final signal = detectFactFeedback(text);
    if (signal == null) return 0;
    final delta = signal == 'confirm' ? 1 : -1;
    var applied = 0;
    for (final id in ids) {
      try {
        if (await _store.confirmFact(id, delta: delta) != null) applied += 1;
      } catch (_) {
        // 单条失败不影响其它
      }
    }
    // v2.3.6（P0.6）：用户确认/否定也是能力档案的**既有证据信号**（不新造事件）。
    if (applied > 0) {
      try {
        await _competence.noteSignal(
          delta < 0 ? 'reject' : 'confirm',
          domain: _pendingCompetenceDomainOf(sessionId),
          count: math.min(3, applied),
        );
      } catch (_) {
        // 能力证据失败不影响事实计数
      }
    }
    return applied;
  }

  List<String> _termsOf(String text, {int max = 8}) {
    final grams = bigramsOf(text).toList(growable: false);
    if (grams.length <= max) return grams;
    return grams.take(max).toList(growable: false);
  }

  /// 生成要追加到 system prompt 末尾的整段注入文本。
  Future<BrainInjection> buildInjection({
    required BrainConfig config,
    required String characterId,
    String? sessionId,
    required String currentInput,
    List<String> recentUserTexts = const <String>[],
    Set<String> recentMessageIds = const <String>{},
    int baseSystemChars = 0,
    List<String> entityIds = const <String>[],
    String characterName = '',
    // v2.3.6（P0.6）：能力档位 + 护栏评估（域 / 规则 / 红线 / 是否不可逆动作）。
    // 规则/红线来自「专业规范」设置（每行一条）；不传域时按当前用户消息自动判断，
    // 只有已有档案的域参与匹配，都不命中才回落 general。
    String? competenceDomain,
    List<String> competenceRules = const <String>[],
    List<String>? competenceRedlines,
    bool irreversible = false,
    int? turn,
  }) async {
    if (!config.anyEnabled || characterId.trim().isEmpty) {
      return const BrainInjection();
    }

    // v2.3.5（P0.5）：U 层（设备级用户档案）+「当前角色」行**先渲染、先预留预算**。
    // U 的 safety/pinned 字段必须 100% 注入，不参与配额/冷却，也不被后面的回忆挤掉。
    var profileRows = const <UserProfileEntry>[];
    try {
      profileRows = await _store.userProfileForPrompt();
    } catch (_) {}
    final profileSection = renderUserProfileSection(profileRows);
    final characterLine = renderCharacterLine(characterId, characterName);

    // v2.3.6（P0.6）：能力档位行 + 命中硬安全时的「必须提示」约束。
    // **硬安全与能力档位无关**：U 层的过敏/禁忌无条件参与评估；不可逆动作永远要确认。
    CompetenceExplain? competence;
    GuardrailResult? guardrail;
    var competenceLine = '';
    var hardSafetyLine = '';
    try {
      final domain = await _resolveCompetenceDomain(
        currentInput,
        explicitDomain: competenceDomain,
      );
      final pendingKey = (sessionId ?? '').trim();
      if (pendingKey.isNotEmpty) {
        _pendingCompetenceDomains[pendingKey] = domain;
        _pendingCompetenceTexts[pendingKey] = currentInput;
      }
      competence = await _competence.get(domain);
      final safetyTexts = <String>[
        for (final row in profileRows)
          if (row.safety == 1) '${row.label}：${row.value}',
      ];
      final redlines =
          competenceRedlines ??
          competenceRules
              .where((rule) => _guardrailRedlinePattern.hasMatch(rule))
              .toList(growable: false);
      guardrail = evaluateGuardrail(
        domain: domain,
        text: currentInput,
        competence: competence,
        rules: competenceRules,
        redlines: redlines,
        safety: safetyTexts,
        irreversible: irreversible,
      );
      await _logGuardrail(guardrail, sessionId: sessionId, turn: turn);
      competenceLine = renderCompetenceLine(
        domain: domain,
        level: guardrail.level,
        tier: guardrail.tier,
      );
      hardSafetyLine = renderHardSafetyLine(guardrail);
    } catch (_) {
      // 能力/护栏不可用不影响对话（硬安全相关的 U 层仍照常注入）。
    }

    final reserved =
        (profileSection.isEmpty ? 0 : profileSection.length + 2) +
        (characterLine.isEmpty ? 0 : characterLine.length + 2) +
        (competenceLine.isEmpty ? 0 : competenceLine.length + 2) +
        (hardSafetyLine.isEmpty ? 0 : hardSafetyLine.length + 2);
    final budget = config.systemInjectMaxChars - baseSystemChars - reserved;
    if (budget <= 0) {
      // 连 U/安全/档位/角色行都放不下：只给它们（安全字段优先；外层 composeInjection
      // 仍会按行兜底，绝不为了回忆把关键安全提示挤掉）。
      final emergency = <String>[
        if (profileSection.isNotEmpty) profileSection,
        if (hardSafetyLine.isNotEmpty) hardSafetyLine,
        if (competenceLine.isNotEmpty) competenceLine,
        if (characterLine.isNotEmpty) characterLine,
      ].join('\n\n');
      return BrainInjection(
        text: emergency,
        personaLine: '',
        competenceExplain: guardrail?.toJson(),
      );
    }

    var personaLine = '';
    final items = <RecallItem>[];
    final terms = <String, List<String>>{};
    final components = <String, Map<String, double>>{};
    final scores = <String, double>{};
    final recallLines = <String>[];

    /// v2.3.4：注入事实的置信/来源明细（explain 用）。
    final factExplain =
        <String, ({String id, String side, double conf, String sourceKind})>{};

    /// 注入行 → 事实 id（用于算「真正注入了哪些事实」）。
    final factLineIds = <String, String>{};

    final weights = await RecallWeights.load();
    final wRel = weights.weightOf('relevance');
    final wRec = weights.weightOf('recency');
    final wTop = weights.weightOf('topic');
    final normalizer = math.max(0.001, wRel + wRec + wTop);

    // 1) 人格：一句「表达倾向」（下层只返回值，标签只在这里拼一次）。
    if (config.personaEnabled) {
      try {
        final traits = await _store.personaTraits(characterId);
        final self = describeSelfTendency(traits).trim();
        final user = describeUserPreference(traits).trim();
        if (self.isNotEmpty || user.isNotEmpty) {
          personaLine = [
            if (self.isNotEmpty) '你的表达倾向：$self',
            if (user.isNotEmpty) '对方的沟通偏好：$user',
          ].join('\n');
        }
      } catch (_) {
        personaLine = '';
      }
    }

    // 2) 情绪（v0.4.5x，对齐 dsh-brain v2.3.1 §4）：**不再注入**「当前心情 / 此刻状态」。
    // 模型不该从一个随时间衰减的本地数值替用户下"累不累"的结论；心情只当内部状态
    // （observeTurn 里更新、设置页展示），不进 prompt。

    // 3) 记忆：相关原文片段 + 事实 + 情节。
    if (config.memoryEnabled) {
      try {
        final candidates = await _store.recallCandidates(
          characterId: characterId,
          sessionId: sessionId,
        );
        final now = DateTime.now();
        for (final candidate in candidates) {
          // 只召回用户自己说过的话（store 侧已按 role 过滤，这里再守一道）。
          if (candidate.role != 'user') continue;
          if (recallLines.length >= config.recallTurnLimit) break;
          if (recentMessageIds.contains(candidate.messageId)) continue;
          if (isNoiseRecallText(candidate.text, candidate.role)) continue;
          final relevance = bigramRelevance(currentInput, candidate.text);
          if (relevance <= 0) continue;
          final hours = now.difference(candidate.createdAt).inHours;
          final recency = (1 / (1 + hours / 24)).clamp(0.0, 1.0);
          var topic = 0.0;
          for (final previous in recentUserTexts) {
            final value = bigramRelevance(previous, candidate.text);
            if (value > topic) topic = value;
          }
          final score =
              (relevance * wRel + recency * wRec + topic * wTop) / normalizer +
              math.min(candidate.useCount, 5) * 0.02;
          if (score < 0.06) continue;
          final snippet = oneLine(candidate.text, config.recallSnippetChars);
          if (snippet.isEmpty) continue;
          recallLines.add(
            '- 你以前说过（${timeLabel(candidate.createdAt)}）：$snippet',
          );
          items.add(
            RecallItem(
              kind: 'turn',
              id: candidate.messageId,
              line: snippet,
              terms: _termsOf(candidate.text),
            ),
          );
          terms[candidate.messageId] = _termsOf(candidate.text);
          components[candidate.messageId] = recallComponents(
            relevance: relevance,
            recency: recency,
            topic: topic,
          );
          scores[candidate.messageId] = score;
        }

        // 事实（v2.3.2：按作用域过滤，fail-closed；拿不到会话就只给 global）。
        // v2.3.4：注入行前缀表达置信/来源（没把握 / 推测），不改行格式与预算。
        if (recallLines.length < config.recallTurnLimit) {
          for (final side in <String>['user', 'self']) {
            if (recallLines.length >= config.recallTurnLimit) break;
            final facts = await _store.factsForPrompt(
              side,
              characterId: characterId,
              query: currentInput,
              limit: config.recallFactLimit,
              sessionId: sessionId,
              entityIds: entityIds,
              filterEnabled: config.factScopeFilter,
            );
            for (final fact in facts) {
              if (recallLines.length >= config.recallTurnLimit) break;
              final conf = fact.conf;
              final sourceKind = fact.sourceKind;
              final prefix = factWording(conf: conf, sourceKind: sourceKind);
              final line =
                  '- ${fact.side == 'self' ? '你自己' : '用户'}：$prefix${fact.text}';
              recallLines.add(line);
              factLineIds[line] = fact.id;
              items.add(RecallItem(kind: 'fact', id: fact.id, line: line));
              factExplain[fact.id] = (
                id: fact.id,
                side: fact.side,
                conf: conf,
                sourceKind: sourceKind,
              );
              terms[fact.id] = _termsOf(fact.text);
              components[fact.id] = recallComponents(
                relevance: bigramRelevance(currentInput, fact.text),
              );
              scores[fact.id] = fact.weight;
            }
          }
        }

        // 情节。
        if (recallLines.length < config.recallTurnLimit) {
          final episodes = await _store.recentEpisodes(
            characterId: characterId,
            limit: 20,
          );
          for (final episode in episodes) {
            if (recallLines.length >= config.recallTurnLimit) break;
            // 记忆域隔离：只召回本会话产出的情节（跨对话默认不串）。
            if (sessionId != null &&
                sessionId.trim().isNotEmpty &&
                episode.sessionId != sessionId) {
              continue;
            }
            final relevance = bigramRelevance(currentInput, episode.summary);
            if (relevance <= 0.02) continue;
            final line = '- 更早的片段：${oneLine(episode.summary, 80)}';
            recallLines.add(line);
            items.add(RecallItem(kind: 'episode', id: episode.id, line: line));
            terms[episode.id] = _termsOf(episode.summary);
            components[episode.id] = recallComponents(
              relevance: relevance,
              salience: episode.salience,
            );
            scores[episode.id] = relevance * wRel + episode.salience * 0.2;
          }
        }
      } catch (_) {
        items.clear();
        terms.clear();
        components.clear();
        scores.clear();
        recallLines.clear();
      }
    }

    // 4) 预算内组装（U 层 + 角色行预留；先砍回忆，再砍人格）。
    String recallText() =>
        recallLines.isEmpty ? '' : '【工作记忆 · 相关回忆】\n${recallLines.join('\n')}';
    List<String> keptFactIds() => <String>[
      for (final line in recallLines)
        if (factLineIds[line] != null) factLineIds[line]!,
    ];

    List<String> buildParts() => <String>[
      if (profileSection.isNotEmpty) profileSection,
      // v2.3.6：硬安全段紧跟 U 层；能力档位行随后（都预留预算，不被回忆挤掉）。
      if (hardSafetyLine.isNotEmpty) hardSafetyLine,
      if (competenceLine.isNotEmpty) competenceLine,
      if (personaLine.isNotEmpty) '【人格】$personaLine',
      if (recallLines.isNotEmpty) recallText(),
      if (characterLine.isNotEmpty) characterLine,
    ];
    var text = buildParts().join('\n\n');
    var dropped = 0;
    while (text.length > budget && recallLines.isNotEmpty) {
      recallLines.removeLast();
      dropped++;
      text = buildParts().join('\n\n');
    }
    if (text.length > budget) {
      personaLine = '';
      text = buildParts().join('\n\n');
    }
    // 极端预算下仍超（U 层本身很长）：**不再按行裁 U/硬安全/档位/角色行**。
    // 这些是"必须注入"的保留段；总长度由外层 `composeInjection` 按整行兜底（从末尾裁），
    // 关键安全提示不会被回忆挤掉。

    final keptIdsList = keptFactIds();
    // v2.3.4：真正注入了低置信/推测事实 → 尾部追加一句元认知短约束。
    final needsHint = keptIdsList.any((id) {
      final info = factExplain[id];
      if (info == null) return false;
      return info.conf < kLowConfidenceThreshold ||
          info.sourceKind == 'inferred';
    });
    if (needsHint) text = '$text\n\n$kUncertainFactHint';
    if (text.isEmpty) return const BrainInjection();

    final keptItems = <RecallItem>[
      for (final item in items)
        if (recallLines.any((line) => line.contains(item.line))) item,
    ];
    if (keptItems.isNotEmpty) {
      try {
        await _store.recordInjected(characterId, keptItems);
        _pending[characterId] = _PendingInjection(
          items: keptItems,
          terms: {
            for (final item in keptItems)
              if (terms[item.id] != null) item.id: terms[item.id]!,
          },
          components: {
            for (final item in keptItems)
              if (components[item.id] != null) item.id: components[item.id]!,
          },
          scores: {
            for (final item in keptItems)
              if (scores[item.id] != null) item.id: scores[item.id]!,
          },
        );
      } catch (_) {}
    }

    // v2.3.4（P0a）：记下本轮真正注入的事实 id（供下一轮确认/否定计数；同会话覆盖）。
    final key = (sessionId ?? '').trim();
    if (key.isNotEmpty) _pendingFactIds[key] = List<String>.of(keptIdsList);

    // v2.3.4：`recall-explain` 明细（facts 给 conf/sourceKind；召回原文给 score/components）。
    final explain = <Map<String, Object?>>[
      for (final id in keptIdsList)
        if (factExplain[id] != null)
          <String, Object?>{
            'id': id,
            'kind': 'fact',
            'side': factExplain[id]!.side,
            'score': null,
            'components': null,
            'conf': factExplain[id]!.conf,
            'sourceKind': factExplain[id]!.sourceKind,
          },
      for (final item in keptItems)
        if (item.kind != 'fact')
          <String, Object?>{
            'id': item.id,
            'kind': item.kind,
            'side': null,
            'score': scores[item.id],
            'components': components[item.id],
            'conf': null,
            'sourceKind': null,
          },
    ];

    return BrainInjection(
      text: text,
      items: keptItems,
      personaLine: text.contains('【人格】') ? personaLine : '',
      recallChars: recallText().length,
      dropped: dropped,
      injectedFactIds: keptIdsList,
      explain: explain,
      competenceExplain: guardrail?.toJson(),
    );
  }

  /// 护栏日志：每次评估一行（`evaluateGuardrail` 内自动调用；失败不影响对话）。
  Future<void> _logGuardrail(
    GuardrailResult result, {
    String? sessionId,
    int? turn,
  }) async {
    try {
      await _competence.logGuardrail(
        result: result,
        sessionId: sessionId,
        turn: turn,
      );
    } catch (_) {
      // 日志写失败不影响注入
    }
  }

  /// 一轮结束后后台静默整理：情绪 / 人格 / 事实 / 情节 / 召回学习。
  Future<void> observeTurn({
    required BrainConfig config,
    required String characterId,
    required String sessionId,
    required List<String> turnMessageIds,
    required String userText,
    required String assistantText,
  }) async {
    if (!config.anyEnabled || characterId.trim().isEmpty) return;
    final competenceSession = sessionId.trim();
    // 同一轮 buildInjection 可能被显式指定了域；优先沿用那一轮的域，
    // 不能在这里用自动检测覆盖，否则下一轮确认/否定证据会记错域。
    final pendingDomain = _pendingCompetenceDomains[competenceSession];
    final pendingText = _pendingCompetenceTexts[competenceSession];
    final competenceDomain = pendingDomain != null && pendingText == userText
        ? pendingDomain
        : await _resolveCompetenceDomain(userText);
    if (competenceSession.isNotEmpty) {
      _pendingCompetenceDomains[competenceSession] = competenceDomain;
      _pendingCompetenceTexts[competenceSession] = userText;
    }

    // 情绪：先衰减再按信号 EMA 更新，落库 + 轨迹（仅内部状态，v0.4.5x 起不再注入）。
    MoodState? mood;
    if (config.moodEnabled) {
      try {
        final current = await _store.mood(characterId) ?? MoodState.initial();
        final update = applyMoodTurn(
          current,
          userText: userText,
          assistantText: assistantText,
        );
        mood = update.state;
        // v0.4.55：数值没变（无信号 / 深夜已衰减过）就不写轨迹行，避免每轮加噪点。
        if (update.changed) {
          await _store.saveMood(
            characterId,
            update.state,
            reason: update.reason,
          );
        }
      } catch (_) {}
    }

    // 人格：有变化才写回。
    if (config.personaEnabled) {
      try {
        final traits = await _store.personaTraits(characterId);
        final update = collectTraits(
          traits,
          userText: userText,
          assistantText: assistantText,
        );
        if (update.changed) {
          await _store.savePersonaTraits(characterId, update.traits);
        }
      } catch (_) {}
    }

    if (config.memoryEnabled) {
      // 事实：用户侧 + 助手侧（规则抽取）。
      // v2.3.2：长期画像 → global，event/other → 本会话（scope_id = sessionId）。
      try {
        final userFacts = extractUserFacts(userText);
        if (userFacts.isNotEmpty) {
          final produced = await _store.mergeFacts(
            'user',
            userFacts,
            characterId: characterId,
            sessionId: sessionId,
            // v2.3.4：规则抽取 = 对话里明确说过的 → user_said。
            sourceKind: 'user_said',
          );
          // v2.3.6（P0.6）：规则抽取产出是能力档案的**既有证据信号**（边际递减，最多 5 次/轮）。
          if (produced > 0) {
            try {
              await _competence.noteSignal(
                'produce',
                domain: competenceDomain,
                count: math.min(5, produced),
              );
            } catch (_) {}
          }
        }
        final selfFacts = extractSelfFacts(assistantText);
        if (selfFacts.isNotEmpty) {
          await _store.mergeFacts(
            'self',
            selfFacts,
            characterId: characterId,
            sessionId: sessionId,
            sourceKind: 'user_said',
          );
        }
      } catch (_) {}

      // 实体层（v0.4.35）：把本轮聊到的患者/客户/项目抽出来、关联原文。
      // 挂在记忆开关下：实体是记忆的一种组织方式，关掉记忆就没有实体。
      if (config.memoryEnabled && turnMessageIds.isNotEmpty) {
        try {
          await _entities.ingestMessages(
            characterId: characterId,
            sessionId: sessionId,
            messages: <IngestMessage>[
              IngestMessage(
                messageId: turnMessageIds.first,
                userText: userText,
                assistantText: assistantText,
                at: DateTime.now(),
              ),
            ],
            // v2.3.3 透传：匿名病例开关 + 症状词表（设置里可改）。
            caseAnchorEnabled: config.caseAnchorEnabled,
            caseSymptomTerms: config.caseSymptomTerms,
          );
        } catch (_) {
          // 实体抽取失败不影响整理
        }
      }

      // 情节：每 N 轮生成一条。
      final counter = (_turnCounters[characterId] ?? 0) + 1;
      _turnCounters[characterId] = counter;
      final every = math.max(1, config.consolidateEveryTurns);
      if (counter % every == 0) {
        try {
          final summary = summarizeEpisode(
            userText: userText,
            assistantText: assistantText,
          );
          if (summary.trim().length >= 10) {
            await _store.addEpisode(
              characterId: characterId,
              sessionId: sessionId,
              turnIds: turnMessageIds,
              summary: summary,
              valence: mood?.valence,
              salience: clamp01(0.45 + (userText.length >= 120 ? 0.05 : 0)),
            );
          }
        } catch (_) {}
      }
    }

    // 召回学习：上一轮注入的条目这轮有没有被用上。
    final pending = _pending.remove(characterId);
    if (pending == null || pending.items.isEmpty) return;
    try {
      await _store.recordUsageFromReply(
        characterId,
        pending.terms,
        assistantText,
      );
      final weights = await RecallWeights.load();
      var usedCount = 0;
      for (final item in pending.items) {
        final itemTerms = pending.terms[item.id] ?? const <String>[];
        final used = itemTerms.any(
          (term) => term.length >= 2 && assistantText.contains(term),
        );
        if (used) usedCount += 1;
        final score = pending.scores[item.id] ?? 0.5;
        weights.update(
          components: pending.components[item.id] ?? const <String, double>{},
          error: used ? (1 - score) : -score,
        );
      }
      await weights.save();
      // v2.3.6（P0.6）：学习层的 used 信号 = 用户"用上了这条"的既有确认信号（不新造事件）。
      if (usedCount > 0) {
        try {
          await _competence.noteSignal(
            'confirm',
            domain: competenceDomain,
            count: math.min(3, usedCount),
          );
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 清空记忆 / 情绪 / 人格（设置页危险操作；`characterId` 为空 = 全部）。
  Future<void> clearAll({String? characterId}) =>
      _store.clearAll(characterId: characterId);

  /// 概览（设置页 / 调试）。
  Future<BrainStats> stats({String? characterId}) =>
      _store.stats(characterId: characterId);

  // -------------------------------------------------------------------------
  // v2.3.6（P0.6）：能力档案 K（用户级）+ 护栏（日志 / 评估）
  // -------------------------------------------------------------------------

  /// 读一条能力档案（含 E 分项；默认域 `general`）。
  Future<CompetenceExplain> competenceOf([String? domain]) =>
      _competence.get(domain);

  /// 所有能力域（按 E 降序）。
  Future<List<CompetenceExplain>> competenceList() => _competence.list();

  /// 一键改档（`auto` / null = 回到证据档；专家只能由用户声明）。
  Future<CompetenceExplain> setCompetenceLevel(String domain, String? level) =>
      _competence.setDeclaredLevel(domain, level);

  /// 评估一次护栏并落 `guardrail_log`（每次评估一行）。
  ///
  /// **硬安全检查始终执行**（与档位无关）；不可逆动作永远 `requiresConfirm`。
  Future<GuardrailResult> evaluateGuardrailForText({
    required String text,
    String? competenceDomain,
    List<String> rules = const <String>[],
    List<String>? redlines,
    bool irreversible = false,
    String? sessionId,
    int? turn,
  }) async {
    final domain = await _resolveCompetenceDomain(
      text,
      explicitDomain: competenceDomain,
    );
    final competence = await _competence.get(domain);
    final safetyRows = await _store.userProfileForPrompt();
    final safety = <String>[
      for (final row in safetyRows)
        if (row.safety == 1) '${row.label}：${row.value}',
    ];
    final result = evaluateGuardrail(
      domain: domain,
      text: text,
      competence: competence,
      rules: rules,
      redlines:
          redlines ??
          rules
              .where((rule) => _guardrailRedlinePattern.hasMatch(rule))
              .toList(growable: false),
      safety: safety,
      irreversible: irreversible,
    );
    await _logGuardrail(result, sessionId: sessionId, turn: turn);
    return result;
  }

  /// 最近护栏日志（设置页"为什么这次要确认"）。
  Future<List<GuardrailLogEntry>> guardrailLog({int limit = 20}) =>
      _competence.guardrailLog(limit: limit);

  // -------------------------------------------------------------------------
  // v2.3.5（P0.5）：U 层 —— 设备级用户档案（设置页显式编辑入口）
  // -------------------------------------------------------------------------

  /// U 层全部字段（按白名单顺序）。
  Future<List<UserProfileEntry>> userProfile() => _store.listUserProfile();

  /// 写一个 U 字段（白名单校验；安全字段强制 safety/pinned/shareable）。
  ///
  /// **只有设置页的显式编辑会调用这里；自动抽取永远不写 U。**
  Future<({bool ok, String? reason, String field, UserProfileEntry? entry})>
  setUserProfile({
    required String field,
    required String value,
    bool? shareable,
    bool? safety,
    bool? pinned,
    bool? confirmed,
    String? source,
  }) => _store.upsertUserProfile(
    field: field,
    value: value,
    shareable: shareable,
    safety: safety,
    pinned: pinned,
    confirmed: confirmed,
    source: source,
  );

  /// 导入后把整批历史「消化」进记忆层（事实 / 情节 / 人格 / 情绪）。
  ///
  /// - 幂等：已有情节的会话跳过；事实按相似度合并去重；
  /// - **开关门控**（v0.4.55，对齐审计 §5）：`memoryEnabled / moodEnabled /
  ///   personaEnabled` 关闭时，对应表一条都不写；
  /// - 事实按 v2.3.2 归因：长期画像 → global，event/other → 该会话作用域；
  /// - 每 40 个会话让出一次事件循环，避免长时间占住 UI isolate；
  /// - 返回处理过的会话数；单会话失败静默跳过。
  Future<int> consolidateImportedSessions({
    int maxSessions = 4000,
    int maxMessagesPerSession = 40,
    bool memoryEnabled = true,
    bool moodEnabled = true,
    bool personaEnabled = true,
  }) async {
    if (!memoryEnabled && !moodEnabled && !personaEnabled) return 0;
    final watched = <String>{
      for (final row in await _db.select(_db.memoryEpisodes).get())
        if (row.sessionId.trim().isNotEmpty) row.sessionId,
    };
    final sessions = await _db.allSessions();
    var done = 0;
    for (final session in sessions) {
      if (done >= maxSessions) break;
      final characterId = (session.characterId ?? '').trim();
      if (characterId.isEmpty) continue;
      if (watched.contains(session.id)) continue;
      try {
        final rows =
            await (_db.select(_db.messages)
                  ..where((t) => t.sessionId.equals(session.id))
                  ..orderBy([(t) => OrderingTerm.asc(t.index)])
                  ..limit(maxMessagesPerSession))
                .get();
        if (rows.isEmpty) continue;
        final userTexts = <String>[];
        final assistantTexts = <String>[];
        for (final row in rows) {
          final text = BrainStore.messageText(row.content);
          if (text.trim().isEmpty) continue;
          if (row.role == 'user') {
            userTexts.add(text);
          } else if (row.role == 'assistant') {
            assistantTexts.add(text);
          }
        }
        if (userTexts.isEmpty) continue;
        if (memoryEnabled) {
          final facts = <FactCandidate>[];
          for (final text in userTexts.take(12)) {
            facts.addAll(extractUserFacts(text));
          }
          if (facts.isNotEmpty) {
            await _store.mergeFacts(
              'user',
              facts,
              characterId: characterId,
              // 导入的每一批来自同一会话：event/other 归该会话作用域。
              sessionId: session.id,
              // v2.3.4：导入的是历史里明确说过的话 → user_said。
              sourceKind: 'user_said',
            );
          }
          final selfFacts = <FactCandidate>[];
          for (final text in assistantTexts.take(4)) {
            selfFacts.addAll(extractSelfFacts(text));
          }
          if (selfFacts.isNotEmpty) {
            await _store.mergeFacts(
              'self',
              selfFacts,
              characterId: characterId,
              sessionId: session.id,
              sourceKind: 'user_said',
            );
          }
          final summary = summarizeEpisode(
            userText: userTexts.first,
            assistantText: assistantTexts.isEmpty ? '' : assistantTexts.first,
          );
          if (summary.trim().length >= 10) {
            await _store.addEpisode(
              characterId: characterId,
              sessionId: session.id,
              turnIds: <String>[for (final row in rows.take(4)) row.id],
              summary: summary,
              salience: 0.5,
            );
          }
        }
        if (personaEnabled) {
          // 记忆开着时由 watched(情节) 保证每会话只整理一次；
          // 记忆关着时没有幂等标记，只在"还没有人格行"时种一次，避免每次启动都漂移。
          final canCollect =
              memoryEnabled || !(await _store.hasPersonaTraits(characterId));
          if (canCollect) {
            final traits = await _store.personaTraits(characterId);
            final update = collectTraits(
              traits,
              userText: userTexts.take(6).join('\n'),
              assistantText: assistantTexts.take(3).join('\n'),
            );
            if (update.changed) {
              await _store.savePersonaTraits(characterId, update.traits);
            }
          }
        }
        if (moodEnabled) {
          if (await _store.mood(characterId) == null) {
            await _store.saveMood(
              characterId,
              MoodState.initial(),
              reason: 'import',
            );
          }
        }
        if (memoryEnabled) watched.add(session.id);
        done++;
        if (done % 40 == 0) {
          await Future<void>.delayed(Duration.zero);
        }
      } catch (_) {
        // 单会话失败不影响其它会话。
      }
    }
    return done;
  }
}

/// 由 `main()` 的 ProviderScope 间接注入数据库；测试可 override。
final Provider<BrainService> brainServiceProvider = Provider<BrainService>(
  (ref) => BrainService(ref.watch(databaseProvider)),
);

// ---------------------------------------------------------------------------
// 注入预算（v0.4.5x，对齐 dsh-brain v2.3.1 §3）
// ---------------------------------------------------------------------------

/// 注入剩余预算：`systemInjectMaxChars` 减去固定 system 文本长度。
///
/// 实体段与易变注入（人格/召回）**共用**这份预算——v2.3.0 的实体段是在
/// `buildInjection` 之后才拼上去的、完全不吃预算，最坏超出 `systemInjectMaxChars`。
int injectionRoom(BrainConfig config, int baseSystemChars) {
  final room = config.systemInjectMaxChars - baseSystemChars;
  return room < 0 ? 0 : room;
}

/// 组装最终注入文本：实体段优先，易变注入用剩余预算。
///
/// - 只在**整行边界**裁剪（不切半句）；
/// - 返回长度保证 `<= maxChars`（`maxChars <= 0` 时返回空串）；
/// - 实体段与易变注入之间空一行（与原来的 `'$entitySection\n\n$injection'` 一致）。
String composeInjection({
  String entitySection = '',
  String variableText = '',
  required int maxChars,
}) {
  if (maxChars <= 0) return '';
  final entity = _trimInjectionLines(entitySection.trim(), maxChars);
  if (entity.isEmpty) return _trimInjectionLines(variableText.trim(), maxChars);
  final room = maxChars - entity.length - 2;
  if (room <= 0) return entity;
  final variable = _trimInjectionLines(variableText.trim(), room);
  return variable.isEmpty ? entity : '$entity\n\n$variable';
}

/// 把一段注入文本按整行裁到 [maxChars]；单行本身超长就整行丢弃（不切半句）。
String _trimInjectionLines(String text, int maxChars) {
  if (text.isEmpty || maxChars <= 0) return '';
  if (text.length <= maxChars) return text;
  final kept = <String>[];
  for (final line in text.split('\n')) {
    final next = kept.isEmpty ? line : '${kept.join('\n')}\n$line';
    if (next.length > maxChars) break;
    kept.add(line);
  }
  return kept.join('\n');
}
