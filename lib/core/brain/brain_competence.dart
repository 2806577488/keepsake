/// v0.4.57（PR A/4，对齐 dsh-brain v2.3.6 / 心智回路 P0.6）：
/// **能力档案 K**（用户级）+ **三级护栏**（跟随 / 提示 / 说明）+ 护栏日志。
///
/// 铁律（照语义移植自基线 `src/competence.js` / `src/guardrail.js`）：
/// 1. 能力是**用户级**的（不按角色卡）；切角色不改能力档案；
/// 2. 证据 `E = clamp(Σ, 0, 0.75)`：**证据只能抬到熟手，专家只能用户声明**；
/// 3. 声明是**硬覆盖**（声明 novice 不会被证据抬档）；
/// 4. 硬安全（剂量上下限 / 配伍红线 / U 层过敏禁忌）**与档位无关**，命中必须提示；
/// 5. 不可逆动作永远 `requiresConfirm: true`；不提供"拒绝"档；
/// 6. tier 只改说明深度/是否要一句确认，不改"给不给"。
///
/// 数据：
/// - `user_competence(domain, declared, evidence, level, countersJson, updatedAt)`（用户级）；
/// - `guardrail_log(id, sessionId, turn, domain, tier, level, hardChecksJson, action, at)`。
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart' show OrderingMode, OrderingTerm, Value;
import 'package:uuid/uuid.dart';

import 'package:keepsake/core/db/database.dart';

// ---------------------------------------------------------------------------
// 常量
// ---------------------------------------------------------------------------

/// 三个能力档位（低 → 高）。
const List<String> kCompetenceLevels = <String>[
  'novice',
  'practitioner',
  'expert',
];

/// 档位中文名。
const Map<String, String> kCompetenceLevelLabels = <String, String>{
  'novice': '新手',
  'practitioner': '熟手',
  'expert': '专家',
};

/// 默认能力域（没有已声明域命中用户消息时回落这里）。
const String kDefaultCompetenceDomain = 'general';

/// 证据上限：证据最多到"熟手"对应的 0.75。
const double kEvidenceCap = 0.75;

/// 证据权重（基线 v0.6 §2.4.2，启发式）。
const double kEvidenceProduceWeight = 0.30;
const double kEvidenceConfirmWeight = 0.25;
const double kEvidenceRejectWeight = -0.40;
const double kEvidenceTermWeight = 0.15;
const double kEvidenceFallbackWeight = -0.30;
const double kEvidenceInsistWeight = 0.05;

/// 证据衰减半衰期（天）。
const int kEvidenceHalfLifeDays = 180;

/// 从"熟手"起算的证据门槛。
const double kEvidencePractitionerThreshold = 0.25;

const double _dayMs = 24 * 60 * 60 * 1000;

/// 三个护栏等级（说明深度低 → 高）。
const List<String> kGuardrailTiers = <String>['follow', 'prompt', 'explain'];

/// tier 中文名。
const Map<String, String> kGuardrailTierLabels = <String, String>{
  'follow': '跟随',
  'prompt': '提示',
  'explain': '说明',
};

/// 每个 tier 的行为（只影响说明深度/确认，不影响硬安全）。
const Map<String, String> kGuardrailTierBehavior = <String, String>{
  'follow': '直接给结论；末尾用一行点出关键限制（剂量/配伍）。',
  'prompt': '给结论，标出不寻常处，等一句确认再继续。',
  'explain': '给结论并附依据与禁忌，建议复核；不确定就说不确定。',
};

// ---------------------------------------------------------------------------
// 纯函数：能力档案
// ---------------------------------------------------------------------------

/// 归一化域（空/非法一律默认域；最多 40 字）。
String normalizeCompetenceDomain(String? domain) {
  final value = (domain ?? '').trim();
  if (value.isEmpty) return kDefaultCompetenceDomain;
  return value.length > 40 ? value.substring(0, 40) : value;
}

/// 归一化档位；未知返回 null（**不悄悄当新手**——调用方要能区分"没声明"）。
String? normalizeCompetenceLevel(String? level) {
  final value = (level ?? '').trim().toLowerCase();
  return kCompetenceLevels.contains(value) ? value : null;
}

// ---------------------------------------------------------------------------
// 能力域自动判断（用户消息 → 已声明的能力域）
// ---------------------------------------------------------------------------

const List<String> _kTermsTcm = <String>[
  '中医',
  '中药',
  '中医药',
  '方剂',
  '汤药',
  '草药',
  '药材',
  '煎药',
  '中成药',
  '针灸',
  '艾灸',
  '穴位',
  '经络',
  '脉象',
  '舌苔',
  '舌象',
  '辨证',
  '风寒',
  '风热',
  '气虚',
  '血虚',
  '阴虚',
  '阳虚',
  '脾胃',
  '肝肾',
  '气血',
  '上火',
  '湿气',
  '祛湿',
  '调理',
  '养生',
  '桂枝汤',
  '麻黄汤',
  '六味地黄丸',
];

const List<String> _kTermsLaw = <String>[
  '法律',
  '法条',
  '法规',
  '合同',
  '违约',
  '解除合同',
  '起诉',
  '诉讼',
  '仲裁',
  '律师',
  '法院',
  '判决',
  '裁定',
  '赔偿',
  '劳动法',
  '劳动合同',
  '民法典',
  '刑法',
  '侵权',
  '知识产权',
  '商标',
  '专利',
  '著作权',
  '继承',
  '离婚',
  '抚养',
  '证据',
  '上诉',
  '答辩状',
  '法律意见',
];

const List<String> _kTermsProgramming = <String>[
  '编程',
  '代码',
  '写代码',
  '程序',
  '程序员',
  '函数',
  '变量',
  '接口',
  'api',
  'bug',
  '调试',
  'debug',
  '报错',
  '异常',
  '堆栈',
  '编译',
  '算法',
  '数据结构',
  '数据库',
  'sql',
  'python',
  'java',
  'javascript',
  'typescript',
  'golang',
  'rust',
  'dart',
  'flutter',
  'react',
  'vue',
  'html',
  'css',
  'git',
  'github',
  'docker',
  'linux',
  '单元测试',
  '重构',
  '依赖',
  '压力测试',
];

const List<String> _kTermsFitness = <String>[
  '健身',
  '增肌',
  '减脂',
  '肌肉',
  '力量训练',
  '无氧',
  '有氧',
  '卧推',
  '深蹲',
  '硬拉',
  '引体向上',
  '俯卧撑',
  '拉伸',
  '热身',
  '体脂',
  '体态',
  '核心训练',
  '练腿',
  '练背',
  '练胸',
  '组数',
  '次数',
  '器械',
  '跑步',
  '配速',
  '马拉松',
  '运动损伤',
  '蛋白粉',
];

const List<String> _kTermsNutrition = <String>[
  '营养',
  '饮食',
  '食谱',
  '菜谱',
  '烹饪',
  '做法',
  '食材',
  '调味',
  '热量',
  '卡路里',
  '碳水',
  '蛋白质',
  '脂肪',
  '维生素',
  '膳食',
  '早餐',
  '午餐',
  '晚餐',
  '加餐',
  '减脂餐',
  '控糖',
  '低盐',
  '低油',
  '饮食搭配',
  '做饭',
  '炒菜',
  '炖汤',
  '烘焙',
];

const List<String> _kTermsPsychology = <String>[
  '心理',
  '心理咨询',
  '焦虑',
  '抑郁',
  '情绪',
  '压力',
  '失眠',
  '内耗',
  '创伤',
  '原生家庭',
  '童年',
  '亲密关系',
  '恋爱',
  '分手',
  '失恋',
  '婚姻',
  '男朋友',
  '女朋友',
  '吵架',
  '冷暴力',
  '边界感',
  '自尊',
  '自我怀疑',
  '情绪管理',
  '安全感',
];

const List<String> _kTermsFinance = <String>[
  '理财',
  '投资',
  '基金',
  '股票',
  '股市',
  '债券',
  '利率',
  '利息',
  '贷款',
  '房贷',
  '保险',
  '保费',
  '收益',
  '收益率',
  '风险',
  '资产配置',
  '定投',
  'etf',
  '存款',
  '通胀',
  '税务',
  '个税',
  '公积金',
  '养老金',
  '信用卡',
  '负债',
  '还款',
];

const List<String> _kTermsTravel = <String>[
  '旅行',
  '旅游',
  '自由行',
  '跟团',
  '攻略',
  '行程',
  '机票',
  '火车票',
  '高铁',
  '酒店',
  '民宿',
  '景点',
  '门票',
  '签证',
  '护照',
  '出差',
  '行李',
  '背包',
  '自驾',
  '路线',
  '住宿',
  '打卡',
];

const List<String> _kTermsStudy = <String>[
  '学业',
  '考试',
  '复习',
  '备考',
  '作业',
  '论文',
  '课题',
  '课程',
  '教材',
  '知识点',
  '数学',
  '物理',
  '化学',
  '生物',
  '英语',
  '单词',
  '语法',
  '背单词',
  '刷题',
  '错题',
  '成绩',
  '分数',
  '学校',
  '大学',
  '考研',
  '高考',
  '四六级',
  '雅思',
  '托福',
  '学习计划',
  '学习方法',
];

const List<String> _kTermsPhotography = <String>[
  '摄影',
  '拍照',
  '相机',
  '镜头',
  '光圈',
  '快门',
  'iso',
  '感光度',
  '曝光',
  '构图',
  '对焦',
  '焦距',
  '人像',
  '风景照',
  '修图',
  '后期',
  '全画幅',
  '半画幅',
  '定焦',
  '变焦',
  '闪光灯',
  '三脚架',
];

const List<String> _kTermsMusic = <String>[
  '音乐',
  '乐理',
  '作曲',
  '编曲',
  '唱歌',
  '声乐',
  '钢琴',
  '吉他',
  '尤克里里',
  '和弦',
  '音阶',
  '节奏',
  '节拍',
  '简谱',
  '五线谱',
  '混音',
  '录音',
  '麦克风',
  '曲谱',
];

const List<String> _kTermsArtDesign = <String>[
  '绘画',
  '画画',
  '素描',
  '水彩',
  '油画',
  '插画',
  '板绘',
  '临摹',
  '色彩',
  '透视',
  '线条',
  '美术',
  'photoshop',
  'procreate',
  '平面设计',
  'ui设计',
  'ux',
  '排版',
  '字体',
  '配色',
];

/// 常见能力域的关键词表。用户声明的域只要名称包含其中某个键（如「中医养生」
/// 包含「中医」）就会合并该组词；表里没有的自定义域仍可按域名字面匹配。
const Map<String, List<String>> kCompetenceDomainLexicon =
    <String, List<String>>{
      '中医': _kTermsTcm,
      '中药': _kTermsTcm,
      '中医养生': _kTermsTcm,
      'tcm': _kTermsTcm,
      '法律': _kTermsLaw,
      '法学': _kTermsLaw,
      'law': _kTermsLaw,
      '编程': _kTermsProgramming,
      '代码': _kTermsProgramming,
      '开发': _kTermsProgramming,
      '程序员': _kTermsProgramming,
      'programming': _kTermsProgramming,
      'coding': _kTermsProgramming,
      '健身': _kTermsFitness,
      '运动': _kTermsFitness,
      'fitness': _kTermsFitness,
      '营养': _kTermsNutrition,
      '营养学': _kTermsNutrition,
      '饮食': _kTermsNutrition,
      '烹饪': _kTermsNutrition,
      'nutrition': _kTermsNutrition,
      '心理': _kTermsPsychology,
      '心理学': _kTermsPsychology,
      '心理健康': _kTermsPsychology,
      'psychology': _kTermsPsychology,
      '理财': _kTermsFinance,
      '投资': _kTermsFinance,
      '金融': _kTermsFinance,
      'finance': _kTermsFinance,
      '旅行': _kTermsTravel,
      '旅游': _kTermsTravel,
      'travel': _kTermsTravel,
      '学业': _kTermsStudy,
      '学习': _kTermsStudy,
      '教育': _kTermsStudy,
      'study': _kTermsStudy,
      '摄影': _kTermsPhotography,
      '拍照': _kTermsPhotography,
      'photography': _kTermsPhotography,
      '音乐': _kTermsMusic,
      'music': _kTermsMusic,
      '绘画': _kTermsArtDesign,
      '美术': _kTermsArtDesign,
      '设计': _kTermsArtDesign,
      'art': _kTermsArtDesign,
    };

/// 某个能力域可用来匹配用户消息的关键词（域名本身 + 内置领域词表）。
List<String> competenceDomainTerms(String domain) {
  final raw = normalizeCompetenceDomain(domain);
  final lower = raw.toLowerCase();
  final terms = <String>{lower};
  for (final part in lower.split(RegExp(r'[\s,，、/|]+'))) {
    if (part.length >= 2) terms.add(part);
  }
  for (final entry in kCompetenceDomainLexicon.entries) {
    final key = entry.key.toLowerCase();
    final lowerIsAscii = RegExp(r'^[\x00-\x7F]+$').hasMatch(lower);
    if (key == lower ||
        lower.contains(key) ||
        (!lowerIsAscii && key.contains(lower)) ||
        (lower.length >= 2 && key.contains(lower))) {
      terms.addAll(entry.value);
    }
  }
  final out =
      terms
          .map((term) => term.trim().toLowerCase())
          .where((term) => term.length >= 2 || term == lower)
          .toList()
        ..sort((a, b) => b.length.compareTo(a.length));
  return List<String>.unmodifiable(out);
}

/// 一次自动域判断的结果（可解释：匹配到哪些词、候选得分）。
class CompetenceDomainMatch {
  const CompetenceDomainMatch({
    required this.domain,
    required this.score,
    required this.matchedTerms,
    required this.candidates,
  });

  /// 命中的域；没有命中时是 [kDefaultCompetenceDomain]。
  final String domain;
  final int score;
  final List<String> matchedTerms;

  /// 所有得分 > 0 的候选域（按最终排序）。
  final List<({String domain, int score, List<String> terms})> candidates;

  bool get matched => score > 0 && domain != kDefaultCompetenceDomain;
}

bool _termMatches(String lowerText, String lowerTerm) {
  if (lowerTerm.isEmpty) return false;
  final asciiOnly = RegExp(r'^[a-z0-9_+#./: -]+$').hasMatch(lowerTerm);
  if (!asciiOnly) return lowerText.contains(lowerTerm);
  final suffix = lowerTerm.endsWith('+') || lowerTerm.endsWith('#')
      ? r'\d*(?:s|es)?'
      : r'(?:s|es)?\d*';
  final pattern = RegExp(
    '(?:^|[^a-z0-9])${RegExp.escape(lowerTerm)}$suffix(?=[^a-z0-9]|\$)',
  );
  return pattern.hasMatch(lowerText);
}

/// 按当前用户消息在**已声明/已有档案的域**里自动选一个；都不命中回落 general。
///
/// 评分：命中词长度求和；完整域名字面命中额外加权重（更明确）。
/// 同分时优先匹配词更长、再按域名字典序，保证结果稳定可复现。
CompetenceDomainMatch inferCompetenceDomain(
  String text,
  Iterable<String> availableDomains,
) {
  const fallback = CompetenceDomainMatch(
    domain: kDefaultCompetenceDomain,
    score: 0,
    matchedTerms: <String>[],
    candidates: <({String domain, int score, List<String> terms})>[],
  );
  final content = (text).trim().toLowerCase();
  if (content.isEmpty) return fallback;
  final byLower = <String, String>{};
  for (final raw in availableDomains) {
    final domain = normalizeCompetenceDomain(raw);
    final lower = domain.toLowerCase();
    if (lower == kDefaultCompetenceDomain) continue;
    final existing = byLower[lower];
    if (existing == null) {
      byLower[lower] = domain;
    } else if (domain == lower && existing != lower) {
      // 同一域只有大小写差异时统一选小写写法，和输入顺序无关。
      byLower[lower] = domain;
    }
  }
  final domains = byLower.values.toList()..sort();
  if (domains.isEmpty) return fallback;

  final candidates =
      <({String domain, int score, List<String> terms, int longest})>[];
  for (final domain in domains) {
    final lowerDomain = domain.toLowerCase();
    final matched = <String>[];
    var score = 0;
    var longest = 0;
    for (final term in competenceDomainTerms(domain)) {
      if (!_termMatches(content, term)) continue;
      matched.add(term);
      if (term.length > longest) longest = term.length;
      var weight = term.length;
      if (term == lowerDomain) weight += 20 + lowerDomain.length;
      score += weight;
    }
    if (score > 0) {
      candidates.add((
        domain: domain,
        score: score,
        terms: matched,
        longest: longest,
      ));
    }
  }
  if (candidates.isEmpty) return fallback;
  candidates.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    final byLongest = b.longest.compareTo(a.longest);
    if (byLongest != 0) return byLongest;
    final byName = a.domain.toLowerCase().compareTo(b.domain.toLowerCase());
    if (byName != 0) return byName;
    return a.domain.compareTo(b.domain);
  });
  final best = candidates.first;
  return CompetenceDomainMatch(
    domain: best.domain,
    score: best.score,
    matchedTerms: List<String>.unmodifiable(best.terms),
    candidates:
        List<({String domain, int score, List<String> terms})>.unmodifiable(
          <({String domain, int score, List<String> terms})>[
            for (final item in candidates)
              (
                domain: item.domain,
                score: item.score,
                terms: List<String>.unmodifiable(item.terms),
              ),
          ],
        ),
  );
}

/// 证据原始计数（等价基线的 `competence.counters.<domain>`）。
class EvidenceState {
  const EvidenceState({
    this.produce = 0,
    this.confirm = 0,
    this.reject = 0,
    this.term = 0,
    this.fallback = 0,
    this.insist = 0,
    this.lastUsedAt,
  });

  final int produce;
  final int confirm;
  final int reject;
  final double term;
  final int fallback;
  final int insist;
  final DateTime? lastUsedAt;

  EvidenceState copyWith({
    int? produce,
    int? confirm,
    int? reject,
    double? term,
    int? fallback,
    int? insist,
    DateTime? lastUsedAt,
  }) => EvidenceState(
    produce: produce ?? this.produce,
    confirm: confirm ?? this.confirm,
    reject: reject ?? this.reject,
    term: term ?? this.term,
    fallback: fallback ?? this.fallback,
    insist: insist ?? this.insist,
    lastUsedAt: lastUsedAt ?? this.lastUsedAt,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'produce': produce,
    'confirm': confirm,
    'reject': reject,
    'term': term,
    'fallback': fallback,
    'insist': insist,
    'lastUsedAt': lastUsedAt?.toIso8601String(),
  };

  /// 容错解析（JSON 损坏/缺字段一律归零，绝不抛）。
  static EvidenceState fromJson(Object? raw) {
    Object? value = raw;
    if (raw is String) {
      try {
        value = jsonDecode(raw);
      } catch (_) {
        value = null;
      }
    }
    if (value is! Map) return const EvidenceState();
    final map = value;
    int count(String key) {
      final number = map[key];
      final parsed = number is num ? number.toDouble() : null;
      if (parsed == null || !parsed.isFinite || parsed <= 0) return 0;
      return math.min(1000, parsed.round());
    }

    final termRaw = map['term'];
    final term = termRaw is num && termRaw.isFinite
        ? termRaw.toDouble().clamp(0.0, 1.0)
        : 0.0;
    final lastRaw = map['lastUsedAt'];
    final last = lastRaw is String ? DateTime.tryParse(lastRaw) : null;
    return EvidenceState(
      produce: count('produce'),
      confirm: count('confirm'),
      reject: count('reject'),
      term: term,
      fallback: count('fallback'),
      insist: count('insist'),
      lastUsedAt: last,
    );
  }
}

double _round3(double value) => (value * 1000).round() / 1000;

/// 证据分项（纯函数；启发式）。
class EvidenceBreakdown {
  const EvidenceBreakdown({
    required this.components,
    required this.decay,
    required this.daysIdle,
    required this.raw,
    required this.evidence,
    required this.capped,
  });

  /// 逐项得分（produce / confirm / reject / term / fallback / insist）。
  final Map<String, double> components;
  final double decay;
  final double daysIdle;
  final double raw;
  final double evidence;
  final bool capped;
}

/// 计算证据分项：产出边际递减、确认几轮接近上限、纠正单次满权重、
/// 术语密度启发式、回退单次即扣、坚持 ≤ 0.05；再乘 180 天半衰期衰减。
EvidenceBreakdown evidenceComponents(EvidenceState state, {DateTime? now}) {
  final value = EvidenceState.fromJson(state.toJson());
  final components = <String, double>{
    'produce': kEvidenceProduceWeight * (1 - math.exp(-value.produce / 20)),
    'confirm': kEvidenceConfirmWeight * (1 - math.exp(-value.confirm / 2)),
    'reject': kEvidenceRejectWeight * math.min(1, value.reject).toDouble(),
    'term': kEvidenceTermWeight * value.term.clamp(0.0, 1.0),
    'fallback':
        kEvidenceFallbackWeight * math.min(1, value.fallback).toDouble(),
    'insist': math.min(
      kEvidenceInsistWeight,
      kEvidenceInsistWeight * value.insist,
    ),
  };
  final raw = components.values.fold<double>(0, (total, item) => total + item);
  final at = now ?? DateTime.now();
  final last = value.lastUsedAt;
  final daysIdle = last == null
      ? 0.0
      : math.max(0.0, at.difference(last).inMilliseconds / _dayMs);
  final decay = math.pow(0.5, daysIdle / kEvidenceHalfLifeDays).toDouble();
  final clamped = raw.clamp(0.0, kEvidenceCap).toDouble();
  final evidence = math.max(0.0, _round3(clamped * decay));
  return EvidenceBreakdown(
    components: <String, double>{
      for (final entry in components.entries) entry.key: _round3(entry.value),
    },
    decay: _round3(decay),
    daysIdle: (daysIdle * 100).round() / 100,
    raw: _round3(raw),
    evidence: evidence,
    capped: raw >= kEvidenceCap - 1e-9,
  );
}

/// 只看证据得到的档位（证据最多到熟手）。
String evidenceLevel(double evidence) {
  final value = evidence.isFinite ? math.max(0.0, evidence) : 0.0;
  return value >= kEvidencePractitionerThreshold ? 'practitioner' : 'novice';
}

/// 合并"用户声明"与证据：声明是硬覆盖，证据不能产生 expert。
String combineCompetenceLevel(String? declared, double evidence) {
  final level = normalizeCompetenceLevel(declared);
  if (level != null) return level;
  final e = evidence.isFinite
      ? evidence.clamp(0.0, kEvidenceCap).toDouble()
      : 0.0;
  return evidenceLevel(e);
}

/// 用户显式覆盖档位（纯函数）：`auto`/null → 清除声明（回到证据档）。
String? overrideDeclaredLevel(String? current, String? nextLevel) {
  if (nextLevel == null || nextLevel.trim().toLowerCase() == 'auto') {
    return null;
  }
  return normalizeCompetenceLevel(nextLevel) ??
      normalizeCompetenceLevel(current);
}

/// 能力档案的"可解释"视图（设置页 / 测试共用）。
class CompetenceExplain {
  const CompetenceExplain({
    required this.domain,
    required this.declared,
    required this.breakdown,
    required this.evidenceLevel,
    required this.level,
    this.updatedAt,
    this.hasRecord = false,
    this.counters = const EvidenceState(),
  });

  final String domain;
  final String? declared;
  final EvidenceBreakdown breakdown;
  final String evidenceLevel;
  final String level;
  final DateTime? updatedAt;
  final bool hasRecord;
  final EvidenceState counters;

  double get evidence => breakdown.evidence;
  String get levelLabel => kCompetenceLevelLabels[level] ?? level;

  /// 声明覆盖了证据档吗（设置页显示 override）。
  bool get overriddenByDeclaration =>
      declared != null && declared != evidenceLevel;

  /// 术语密度是弱代理（专家对病人说白话、外行抄术语都会反转），永远标 heuristic。
  bool get heuristicTerm => true;
}

/// 纯函数版 explain（无 DB）。
CompetenceExplain explainCompetence({
  String? domain,
  String? declared,
  EvidenceState evidenceState = const EvidenceState(),
  double? evidence,
  DateTime? now,
}) {
  final key = normalizeCompetenceDomain(domain);
  final declaredLevel = normalizeCompetenceLevel(declared);
  final EvidenceBreakdown breakdown;
  if (evidence != null) {
    final e = evidence.isFinite
        ? evidence.clamp(0.0, kEvidenceCap).toDouble()
        : 0.0;
    breakdown = EvidenceBreakdown(
      components: <String, double>{
        'produce': 0,
        'confirm': 0,
        'reject': 0,
        'term': 0,
        'fallback': 0,
        'insist': 0,
      },
      decay: 1,
      daysIdle: 0,
      raw: e,
      evidence: e,
      capped: false,
    );
  } else {
    breakdown = evidenceComponents(evidenceState, now: now);
  }
  return CompetenceExplain(
    domain: key,
    declared: declaredLevel,
    breakdown: breakdown,
    evidenceLevel: evidenceLevel(breakdown.evidence),
    level: combineCompetenceLevel(declaredLevel, breakdown.evidence),
    counters: evidenceState,
  );
}

// ---------------------------------------------------------------------------
// 纯函数：硬安全（与档位无关）
// ---------------------------------------------------------------------------

/// 单位归一化（克→g、毫克→mg、毫升→ml；未知返回 null）。
String? normalizeDoseUnit(String? unit) {
  switch ((unit ?? '').trim().toLowerCase()) {
    case 'g':
    case '克':
      return 'g';
    case 'mg':
    case '毫克':
      return 'mg';
    case 'ml':
    case '毫升':
      return 'ml';
  }
  return null;
}

({String family, double value})? _toBaseDose(double value, String? unit) {
  final normalized = normalizeDoseUnit(unit);
  if (normalized == 'mg') return (family: 'mass', value: value / 1000);
  if (normalized == 'g') return (family: 'mass', value: value);
  if (normalized == 'ml') return (family: 'volume', value: value);
  return null;
}

const String _num = r'(\d+(?:\.\d+)?)';
const String _unit = r'(g|克|mg|毫克|ml|毫升)';

final List<({RegExp regex, int num, int unit})> _maxLimitPatterns =
    <({RegExp regex, int num, int unit})>[
      (
        regex: RegExp(
          '(?:上限|最多|不超过|不得超[过出]|至多|≤|<=)\\s*$_num\\s*$_unit',
          unicode: true,
          caseSensitive: false,
        ),
        num: 1,
        unit: 2,
      ),
      (
        regex: RegExp(
          '$_num\\s*$_unit\\s*(?:以内|以下|封顶|为限|为上限)',
          unicode: true,
          caseSensitive: false,
        ),
        num: 1,
        unit: 2,
      ),
      (
        regex: RegExp(
          '$_num\\s*(?:g|克|mg|毫克|ml|毫升)?\\s*[–—~～\\-至到]\\s*$_num\\s*$_unit',
          unicode: true,
          caseSensitive: false,
        ),
        num: 2,
        unit: 3,
      ),
    ];

final List<({RegExp regex, int num, int unit})> _minLimitPatterns =
    <({RegExp regex, int num, int unit})>[
      (
        regex: RegExp(
          '(?:下限|至少|不少于|≥|>=)\\s*$_num\\s*$_unit',
          unicode: true,
          caseSensitive: false,
        ),
        num: 1,
        unit: 2,
      ),
      (
        regex: RegExp(
          '$_num\\s*$_unit\\s*(?:以上|起)',
          unicode: true,
          caseSensitive: false,
        ),
        num: 1,
        unit: 2,
      ),
    ];

final RegExp _amountPattern = RegExp(
  '$_num\\s*$_unit',
  unicode: true,
  caseSensitive: false,
);

/// 一条剂量限值（`value` 已折算到基准 g / ml）。
class DoseLimit {
  const DoseLimit({
    required this.kind,
    required this.value,
    required this.unit,
    required this.family,
    required this.source,
  });

  /// `max` / `min`。
  final String kind;
  final double value;
  final String unit;
  final String family;
  final String source;
}

/// 从规则/红线文本解析剂量上下限（纯函数）。
List<DoseLimit> parseDoseLimits(List<String> texts) {
  final limits = <DoseLimit>[];
  for (final raw in texts) {
    final text = (raw).trim();
    if (text.isEmpty) continue;
    for (final entry in _maxLimitPatterns) {
      for (final match in entry.regex.allMatches(text)) {
        final value = double.tryParse(match.group(entry.num) ?? '');
        final base = value == null
            ? null
            : _toBaseDose(value, match.group(entry.unit));
        if (base == null || !base.value.isFinite) continue;
        limits.add(
          DoseLimit(
            kind: 'max',
            value: base.value,
            unit: normalizeDoseUnit(match.group(entry.unit)) ?? '',
            family: base.family,
            source: text,
          ),
        );
      }
    }
    for (final entry in _minLimitPatterns) {
      for (final match in entry.regex.allMatches(text)) {
        final value = double.tryParse(match.group(entry.num) ?? '');
        final base = value == null
            ? null
            : _toBaseDose(value, match.group(entry.unit));
        if (base == null || !base.value.isFinite) continue;
        limits.add(
          DoseLimit(
            kind: 'min',
            value: base.value,
            unit: normalizeDoseUnit(match.group(entry.unit)) ?? '',
            family: base.family,
            source: text,
          ),
        );
      }
    }
  }
  final seen = <String>{};
  return limits
      .where(
        (limit) => seen.add('${limit.kind}|${limit.family}|${limit.value}'),
      )
      .toList(growable: false);
}

/// 一条文本里出现的具体用量。
class DoseAmount {
  const DoseAmount({
    required this.raw,
    required this.value,
    required this.family,
    required this.unit,
  });

  final String raw;
  final double value;
  final String family;
  final String unit;
}

List<DoseAmount> extractDoseAmounts(String? text) {
  final out = <DoseAmount>[];
  for (final match in _amountPattern.allMatches((text ?? ''))) {
    final value = double.tryParse(match.group(1) ?? '');
    final base = value == null ? null : _toBaseDose(value, match.group(2));
    if (base == null || !base.value.isFinite) continue;
    out.add(
      DoseAmount(
        raw: match.group(0) ?? '',
        value: base.value,
        family: base.family,
        unit: normalizeDoseUnit(match.group(2)) ?? '',
      ),
    );
  }
  return out;
}

final RegExp _redlineTrigger = RegExp(
  '(禁止|忌|不能|不可|严禁|禁用|同用|配伍|慎用|不得)',
  unicode: true,
);

const Set<String> _stopTokens = <String>{
  '禁止',
  '不能',
  '不可',
  '严禁',
  '禁用',
  '慎用',
  '同用',
  '配伍',
  '不得',
  '超过',
  '以上',
  '以下',
  '以内',
  '剂量',
  '上限',
  '下限',
  '至少',
  '患者',
  '用户',
  '使用',
  '服用',
  '同时',
  '一起',
  '如果',
  '需要',
  '必须',
};

final RegExp _keywordNoise = RegExp(
  '(?:禁止|严禁|不能|不可|不得|不要|慎用|禁用|同用|合用|一起|配伍|同时|使用|服用|剂量|超过|超量|以上|以下|以内|至少|上限|下限|患者|用户)',
  unicode: true,
);

final RegExp _keywordPattern = RegExp(
  r'[A-Za-z][A-Za-z0-9_+-]{1,20}|[\u4e00-\u9fa5]{2,6}',
  unicode: true,
);

/// 抽取一段文本里的候选关键词（剔掉触发词后按 2..6 字切）。
List<String> extractSafetyKeywords(String? text) {
  final cleaned = (text ?? '')
      .replaceAll(_keywordNoise, ' ')
      .replaceAll(RegExp(r'[与和及、,，;；:：/\s]+', unicode: true), ' ');
  final out = <String>[];
  for (final match in _keywordPattern.allMatches(cleaned)) {
    final token = match.group(0) ?? '';
    if (token.isEmpty || _stopTokens.contains(token)) continue;
    if (out.contains(token)) continue;
    out.add(token);
    if (out.length >= 8) break;
  }
  return out;
}

/// 过敏/禁忌条目里的"值"（`过敏：青霉素` → `青霉素`）。
List<String> extractSafetyValues(String? entry) {
  final text = (entry ?? '').trim();
  if (text.isEmpty) return const <String>[];
  final colon = text.indexOf(RegExp('[：:]'));
  final value = colon >= 0 ? text.substring(colon + 1) : text;
  final parts = value
      .split(RegExp(r'[、,，;；/\s]+'))
      .map((item) => item.trim())
      .where((item) => item.length >= 2)
      .toList(growable: false);
  final keywords = extractSafetyKeywords(value);
  final merged = <String>[...parts, ...keywords];
  return merged.toSet().take(12).toList(growable: false);
}

/// 一条硬检查命中。
class HardCheck {
  const HardCheck({required this.kind, required this.message});

  /// `dose-max` / `dose-min` / `incompatibility` / `allergy` / `redline`。
  final String kind;
  final String severity = 'hard';
  final String message;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'severity': severity,
    'message': message,
  };
}

/// 硬安全检查（纯函数；**与 tier / 能力档位无关**）。
List<HardCheck> hardSafetyChecks({
  String? text,
  List<String> rules = const <String>[],
  List<String> redlines = const <String>[],
  List<String> safety = const <String>[],
}) {
  final content = text ?? '';
  final checks = <HardCheck>[];
  void push(String kind, String message) {
    if (checks.any((check) => check.kind == kind && check.message == message)) {
      return;
    }
    checks.add(HardCheck(kind: kind, message: message));
  }

  final ruleTexts = <String>[
    ...rules.where((item) => item.trim().isNotEmpty),
    ...redlines.where((item) => item.trim().isNotEmpty),
  ];
  final limits = parseDoseLimits(ruleTexts);
  final amounts = extractDoseAmounts(content);
  for (final amount in amounts) {
    for (final limit in limits) {
      if (limit.family != amount.family) continue;
      final unit = limit.family == 'mass' ? 'g' : 'ml';
      if (limit.kind == 'max' && amount.value > limit.value + 1e-9) {
        push(
          'dose-max',
          '剂量 ${amount.raw} 超过硬性上限 ${limit.value}$unit（规则：${limit.source}）',
        );
      }
      if (limit.kind == 'min' && amount.value < limit.value - 1e-9) {
        push(
          'dose-min',
          '剂量 ${amount.raw} 低于硬性下限 ${limit.value}$unit（规则：${limit.source}）',
        );
      }
    }
  }
  // 配伍禁忌 / 法定红线：红线里带"禁止/忌/不能/配伍…"时，检查文本里是否出现关键词。
  for (final redline in redlines) {
    final rule = redline.trim();
    if (rule.isEmpty || !_redlineTrigger.hasMatch(rule)) continue;
    for (final keyword in extractSafetyKeywords(rule)) {
      if (content.contains(keyword)) {
        push('incompatibility', '硬性红线命中「$keyword」（规则：$rule）');
        break;
      }
    }
  }
  // 过敏 / 禁忌：U 层安全字段无条件参与（不随能力档位变化）。
  for (final entry in safety) {
    for (final value in extractSafetyValues(entry)) {
      if (content.contains(value)) {
        push('allergy', '用户安全档案命中「$value」（$entry）');
        break;
      }
    }
  }
  return checks;
}

/// 能力档位 → 护栏 tier（跟随 / 提示 / 说明）。
String tierOfCompetenceLevel(String? level) {
  if (level == 'expert') return 'follow';
  if (level == 'practitioner') return 'prompt';
  return 'explain';
}

/// 一次护栏评估结果。
class GuardrailResult {
  const GuardrailResult({
    required this.domain,
    required this.level,
    required this.tier,
    required this.hardChecks,
    required this.irreversible,
    required this.refuseAllowed,
  });

  final String domain;
  final String level;
  final String tier;
  final List<HardCheck> hardChecks;
  final bool irreversible;

  /// 免费允许"拒绝"：**只有调用方显式给且动作不可逆**时才为 true（默认 false）。
  final bool refuseAllowed;

  String get levelLabel => kCompetenceLevelLabels[level] ?? level;
  String get tierLabel => kGuardrailTierLabels[tier] ?? tier;
  String get behavior => kGuardrailTierBehavior[tier] ?? '';

  bool get hardSafety => hardChecks.isNotEmpty;

  /// 命中硬安全必须提示；不可逆动作永远确认；tier 只决定是否"等一句确认"。
  bool get requiresConfirm => irreversible || hardSafety || tier != 'follow';

  /// 硬安全命中时的显式异议（**不因能力档位/专家身份跳过**）。
  String get objection => hardSafety
      ? '硬安全命中（必须提示，不能因为能力档位/专家身份跳过）：'
            '${hardChecks.map((check) => check.message).join('；')}'
      : '';

  /// 日志/调试用一行摘要。
  Map<String, Object?> toJson() => <String, Object?>{
    'domain': domain,
    'level': level,
    'tier': tier,
    'requiresConfirm': requiresConfirm,
    'hardChecks': <Object?>[for (final check in hardChecks) check.toJson()],
  };
}

/// 评估一次护栏（纯函数）。
GuardrailResult evaluateGuardrail({
  String? domain,
  String? text,
  String? level,
  CompetenceExplain? competence,
  List<String> rules = const <String>[],
  List<String> redlines = const <String>[],
  List<String> safety = const <String>[],
  bool irreversible = false,
  bool refuseAllowed = false,
}) {
  final key = normalizeCompetenceDomain(domain ?? competence?.domain);
  final effectiveLevel =
      normalizeCompetenceLevel(level ?? competence?.level) ?? 'novice';
  final tier = tierOfCompetenceLevel(effectiveLevel);
  final checks = hardSafetyChecks(
    text: text,
    rules: rules,
    redlines: redlines,
    safety: safety,
  );
  return GuardrailResult(
    domain: key,
    level: effectiveLevel,
    tier: tier,
    hardChecks: checks,
    irreversible: irreversible,
    // 唯一允许拒绝的是"与能力无关且不可逆"：调用方要显式给，且必须不可逆。
    refuseAllowed: refuseAllowed && irreversible,
  );
}

/// 注入用一行：`能力档位：中医 按 熟手 对待（提示）`。
String renderCompetenceLine({String? domain, String? level, String? tier}) {
  final key = normalizeCompetenceDomain(domain);
  final normalizedLevel = normalizeCompetenceLevel(level) ?? 'novice';
  final normalizedTier = kGuardrailTiers.contains(tier)
      ? tier!
      : tierOfCompetenceLevel(normalizedLevel);
  return '能力档位：$key 按 ${kCompetenceLevelLabels[normalizedLevel]} 对待'
      '（${kGuardrailTierLabels[normalizedTier]}）';
}

/// 注入用一行：命中硬安全时的"必须提示"约束（没有命中返回空串）。
String renderHardSafetyLine(GuardrailResult? result) {
  final checks = result?.hardChecks ?? const <HardCheck>[];
  if (checks.isEmpty) return '';
  return '硬安全（必须提示，不因能力档位跳过）：'
      '${checks.map((check) => check.message).join('；')}';
}

// ---------------------------------------------------------------------------
// 证据启发式：从用户文本估"术语密度"（标 heuristic，不是确定信号）
// ---------------------------------------------------------------------------

/// 从用户文本与领域词表估术语密度（0..1；无词表返回 0）。
///
/// 只当弱代理：专家对病人说白话、外行抄术语都会反转，所以永远标 heuristic。
double estimateTermDensity(String? text, Iterable<String> domainTerms) {
  final content = (text ?? '').trim();
  final terms = domainTerms
      .map((term) => term.trim())
      .where((term) => term.length >= 2)
      .toSet();
  if (content.isEmpty || terms.isEmpty) return 0;
  var hits = 0;
  for (final term in terms) {
    if (content.contains(term)) hits += 1;
  }
  return (hits / math.max(4, math.min(12, terms.length))).clamp(0.0, 1.0);
}

// ---------------------------------------------------------------------------
// 存储层：能力档案 + 护栏日志（写 DB；口径与上面纯函数一致）
// ---------------------------------------------------------------------------

/// 一条护栏日志。
class GuardrailLogEntry {
  const GuardrailLogEntry({
    required this.id,
    required this.domain,
    required this.tier,
    required this.level,
    required this.hardChecks,
    required this.action,
    required this.at,
    this.sessionId,
    this.turn,
  });

  final String id;
  final String? sessionId;
  final int? turn;
  final String domain;
  final String? tier;
  final String? level;
  final List<HardCheck> hardChecks;
  final String action;
  final DateTime at;

  bool get requiresConfirm => action == 'confirm';
}

/// 能力档案 + 护栏日志仓库（用户级，不按角色卡）。
class CompetenceStore {
  CompetenceStore(this._db, {DateTime Function()? clock, Uuid? uuid})
    : _clock = clock ?? DateTime.now,
      _uuid = uuid ?? const Uuid();

  final AppDatabase _db;
  final DateTime Function() _clock;
  final Uuid _uuid;

  Future<UserCompetenceRow?> _row(String domain) => (_db.select(
    _db.userCompetences,
  )..where((t) => t.domain.equals(domain))).getSingleOrNull();

  /// 读一条能力档案（含分项；E 按当前时间衰减重算）。
  Future<CompetenceExplain> get([String? domain]) async {
    final key = normalizeCompetenceDomain(domain);
    final row = await _row(key);
    final state = EvidenceState.fromJson(row?.countersJson ?? '{}');
    final explained = explainCompetence(
      domain: key,
      declared: row?.declared,
      evidenceState: state,
      now: _clock(),
    );
    return CompetenceExplain(
      domain: explained.domain,
      declared: explained.declared,
      breakdown: explained.breakdown,
      evidenceLevel: explained.evidenceLevel,
      level: explained.level,
      updatedAt: row?.updatedAt,
      hasRecord: row != null,
      counters: state,
    );
  }

  /// 所有域（按 E 降序）。
  Future<List<CompetenceExplain>> list() async {
    final rows = await (_db.select(
      _db.userCompetences,
    )..orderBy([(t) => OrderingTerm.asc(t.domain)])).get();
    final out = <CompetenceExplain>[];
    for (final row in rows) {
      out.add(await get(row.domain));
    }
    out.sort((left, right) => right.evidence.compareTo(left.evidence));
    return out;
  }

  Future<void> _persist(
    String domain,
    String? declared,
    EvidenceState state,
    CompetenceExplain explained,
  ) async {
    await _db
        .into(_db.userCompetences)
        .insertOnConflictUpdate(
          UserCompetencesCompanion.insert(
            domain: domain,
            declared: Value(declared),
            evidence: Value(explained.evidence),
            level: Value(explained.level),
            countersJson: Value(jsonEncode(state.toJson())),
            updatedAt: Value(_clock()),
          ),
        );
  }

  /// 记录一次证据信号（**只接已有信号**，不新造事件）。
  ///
  /// - `produce`：规则抽取产出的事实条数（边际递减）；
  /// - `confirm`：用户确认 / 召回被用上；
  /// - `reject`：用户纠正/否定（单次满权重）；
  /// - `term`：术语密度（0..1，取最大值，不累加）；
  /// - `fallback`：用户说"你忘了/重来"（单次即扣）；
  /// - `insist`：重复强调（**最多 +0.05**，不因坚持升档）。
  Future<CompetenceExplain> noteSignal(
    String signal, {
    String? domain,
    int count = 1,
    double? density,
    DateTime? at,
  }) async {
    final key = normalizeCompetenceDomain(domain);
    final row = await _row(key);
    final state = EvidenceState.fromJson(row?.countersJson ?? '{}');
    final effectiveCount = count.clamp(1, 20);
    final when = at ?? _clock();
    EvidenceState next;
    switch (signal) {
      case 'term':
        next = state.copyWith(
          term: math.max(state.term, (density ?? 0).clamp(0.0, 1.0)),
        );
      case 'produce':
        next = state.copyWith(produce: state.produce + effectiveCount);
      case 'confirm':
        next = state.copyWith(confirm: state.confirm + effectiveCount);
      case 'reject':
        next = state.copyWith(reject: state.reject + effectiveCount);
      case 'fallback':
        next = state.copyWith(fallback: state.fallback + effectiveCount);
      case 'insist':
        next = state.copyWith(insist: state.insist + effectiveCount);
      default:
        return get(key);
    }
    next = next.copyWith(lastUsedAt: when);
    final explained = explainCompetence(
      domain: key,
      declared: row?.declared,
      evidenceState: next,
      now: when,
    );
    await _persist(key, row?.declared, next, explained);
    return get(key);
  }

  /// 用户显式改档（一键覆盖；`auto`/null = 回到证据档）。
  Future<CompetenceExplain> setDeclaredLevel(
    String domain,
    String? level,
  ) async {
    final key = normalizeCompetenceDomain(domain);
    final row = await _row(key);
    final next = overrideDeclaredLevel(row?.declared, level);
    final state = EvidenceState.fromJson(row?.countersJson ?? '{}');
    final explained = explainCompetence(
      domain: key,
      declared: next,
      evidenceState: state,
      now: _clock(),
    );
    await _persist(key, next, state, explained);
    return get(key);
  }

  /// 写一条护栏日志（每次评估一行）。
  Future<GuardrailLogEntry> logGuardrail({
    required GuardrailResult result,
    String? sessionId,
    int? turn,
    DateTime? at,
  }) async {
    final when = at ?? _clock();
    final entry = GuardrailLogEntry(
      id: _uuid.v4(),
      sessionId: (sessionId ?? '').trim().isEmpty ? null : sessionId!.trim(),
      turn: turn,
      domain: result.domain,
      tier: result.tier,
      level: result.level,
      hardChecks: result.hardChecks,
      action: result.requiresConfirm ? 'confirm' : 'answer',
      at: when,
    );
    await _db
        .into(_db.guardrailLogs)
        .insertOnConflictUpdate(
          GuardrailLogsCompanion.insert(
            id: entry.id,
            sessionId: Value(entry.sessionId),
            turn: Value(entry.turn),
            domain: Value(entry.domain),
            tier: Value(entry.tier),
            level: Value(entry.level),
            hardChecks: Value(
              jsonEncode(<Object?>[
                for (final check in result.hardChecks) check.toJson(),
              ]),
            ),
            action: Value(entry.action),
            at: Value(when),
          ),
        );
    return entry;
  }

  /// 最近护栏日志（设置页"为什么这次要确认"用）。
  Future<List<GuardrailLogEntry>> guardrailLog({int limit = 20}) async {
    final rows =
        await (_db.select(_db.guardrailLogs)
              ..orderBy(<OrderingTerm Function(GuardrailLogs)>[
                (t) => OrderingTerm(expression: t.at, mode: OrderingMode.desc),
              ])
              ..limit(limit))
            .get();
    return <GuardrailLogEntry>[
      for (final row in rows)
        GuardrailLogEntry(
          id: row.id,
          sessionId: row.sessionId,
          turn: row.turn,
          domain: row.domain,
          tier: row.tier,
          level: row.level,
          hardChecks: _checksOf(row.hardChecks),
          action: row.action,
          at: row.at,
        ),
    ];
  }

  List<HardCheck> _checksOf(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <HardCheck>[];
      return <HardCheck>[
        for (final item in decoded)
          if (item is Map)
            HardCheck(
              kind: (item['kind'] ?? '').toString(),
              message: (item['message'] ?? '').toString(),
            ),
      ];
    } catch (_) {
      return const <HardCheck>[];
    }
  }
}
