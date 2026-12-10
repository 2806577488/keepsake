/// App 内「自带大脑」的**实体层**（v0.4.35，移植自 dsh-brain 的 `entities.js`）。
///
/// 为什么需要：记忆层是「关于用户」「关于我」两条平铺的线，张三的主诉、李四的处方
/// 全混在 user 侧事实里，换个会话就接不上"上次那个患者"。
///
/// 这一层把**对象**抽出来（患者/客户/项目/宠物），带名字、别名、时间线。
///
/// **抽取策略：宁缺毋滥。** 中文没分隔符，硬抽会把「今天」「这个」当人名，所以只认
/// 明确信号：身份前缀（`患者张三`）、敬称后缀（`张三先生`）、以及已有实体的名字在本轮出现。
/// 抽不出来就不建档案——宁可漏，也不建错。
///
/// 这个文件只有**纯函数**（无 DB、无网络），所以能直接单测；写库逻辑在
/// `brain_entities_store.dart`。
library;

import 'dart:convert';

/// 实体类型（按身份前缀推断）。
const Map<String, String> kEntityKindByPrefix = <String, String>{
  '患者': 'patient',
  '病人': 'patient',
  '病号': 'patient',
  '客户': 'client',
  '来访者': 'client',
  '案主': 'client',
  '项目': 'project',
  '宠物': 'pet',
};

/// 结构化字段白名单（睡眠期巩固用；白名单外的 kind 一律落「备注」）。
const List<String> kEntityFactKinds = <String>[
  '主诉',
  '症状',
  '辨证',
  '治法',
  '处方',
  '医嘱',
  '复诊',
  '检查',
  '过敏',
  '备注',
];

/// 敬称（多字敬称可以剥离；单字「姐/哥」是代号的一部分，保留）。
const List<String> _honorifics = <String>[
  '先生',
  '女士',
  '老师',
  '阿姨',
  '叔叔',
  '伯伯',
  '婶婶',
  '大姐',
  '大哥',
  '哥',
  '姐',
];

/// 明显不是名字的词。
const Set<String> _notNames = <String>{
  '今天', '明天', '昨天', '上午', '下午', '晚上', '这个', '那个', '现在', '刚才',
  '情况', '问题', '时候', '样子', '地方', '东西', '病历', '处方', '复诊', '随访',
  // v0.4.59：`项目维护`/`项目测试` 这类不是项目名，是「对项目做的事」。
  '维护', '开发', '测试', '上线', '优化', '重构', '部署', '运营', '计划', '需求',
  '设计', '实现', '进度', '管理', '方案', '文档', '代码',
};

/// 量词 / 代词 / 虚词 / 通用称呼：**一律不许当对象名**
/// （对齐 dsh-brain v2.3.1 的 `BAD_NAMES`；`这位大姐`/`一个阿姨`/`项目一起做` 就靠它拦掉）。
const Set<String> _badNames = <String>{
  '一个',
  '一位',
  '这位',
  '那位',
  '各位',
  '每个',
  '某个',
  '一起',
  '一些',
  '这些',
  '那些',
  '我们',
  '你们',
  '他们',
  '她们',
  '它们',
  '这个',
  '那个',
  '这里',
  '那里',
  '现在',
  '今天',
  '明天',
  '昨天',
  '时候',
  '问题',
  '情况',
  '东西',
  '地方',
  '样子',
  '不是',
  '没有',
  '什么',
  '怎么',
  '为何',
  '因为',
  '所以',
  '但是',
  '如果',
  '已经',
  '还是',
  '就是',
  '可以',
  '应该',
  '需要',
  '觉得',
  '知道',
  '看到',
  '听到',
  '上次',
  '下次',
  '这次',
  '那次',
  '朋友',
  '大夫',
  '医生',
  '护士',
  '老师',
  '阿姨',
  '叔叔',
  '大姐',
  '大哥',
  '对方',
  '自己',
  '别人',
};

/// 首字是数量/指示字的候选一律丢弃（`一个`/`这位`/`多少`…）。
const String _quantityHeadChars = '一二三四五六七八九十几每各某这那上下多少';

/// 名字里不该出现的常用字（动词/代词/虚词）。
const String _stopNameChars =
    '的了在是我你他她它们这那今明昨上下上来去说问讲要会能想把被给和与就都也很还不没个之其所以因为但如果已经过着到从对为以时候情况问题复诊随访'
    // v0.4.59：`项目页看看` 会被截成「页看」；「页」不是任何对象名的字。
    '页';

/// 常见姓氏（只用于 2 字以上名字的首字校验）。
const String _surnames =
    '王李张刘陈杨黄赵吴周徐孙马朱胡郭何高林罗郑梁谢宋唐许韩冯邓曹彭曾肖田董袁潘于蒋蔡余杜叶程苏魏吕丁任沈姚卢姜崔钟谭陆汪范金石廖贾夏韦付方白邹孟熊秦邱江尹薛闫段雷侯龙史陶黎贺顾毛郝龚邵万钱严覃武戴莫孔向汤';

/// 复姓（3 字名只在这些前缀下启用）。
const List<String> _compoundSurnames = <String>[
  '欧阳',
  '司马',
  '诸葛',
  '上官',
  '东方',
  '独孤',
  '南宫',
  '西门',
  '夏侯',
  '皇甫',
  '尉迟',
  '公孙',
  '长孙',
  '宇文',
  '司徒',
  '令狐',
  '慕容',
  '端木',
  '百里',
  '东郭',
];

/// 名字长度上限（汉字/字母都算一个字符）。
const int _maxNameChars = 12;

// ---------------------------------------------------------------------------
// v2.3.3 匿名病例：没有名字，也能把"这个人"和"那个人"分开
// ---------------------------------------------------------------------------

/// **通用症状词表**（对齐 dsh-brain v2.3.3 的 `CASE_SYMPTOM_TERMS`）。
///
/// 真实使用里用户通常不知道患者姓名（「这个病人头晕三天」），所以对象不能只靠名字
/// 识别。这里只用通用症状词，不绑定任何科室；设置页可以追加/覆盖（见
/// `BrainConfig.caseSymptomTerms` 与 `parseCaseSymptomTerms`）。
const List<String> kCaseSymptomTerms = <String>[
  '头晕',
  '头痛',
  '头疼',
  '偏头痛',
  '眩晕',
  '咳嗽',
  '咳痰',
  '发烧',
  '发热',
  '低烧',
  '高烧',
  '咽痛',
  '嗓子疼',
  '鼻塞',
  '流鼻涕',
  '胃胀',
  '胃痛',
  '腹胀',
  '腹痛',
  '腹泻',
  '便秘',
  '恶心',
  '呕吐',
  '反酸',
  '烧心',
  '食欲不振',
  '失眠',
  '多梦',
  '嗜睡',
  '乏力',
  '疲劳',
  '胸闷',
  '心悸',
  '心慌',
  '气短',
  '气喘',
  '腰痛',
  '腿麻',
  '关节痛',
  '水肿',
  '口干',
  '口苦',
  '盗汗',
  '怕冷',
  '出汗',
  '皮疹',
  '瘙痒',
  '过敏',
  '月经',
  '痛经',
  '白带',
  '尿频',
  '尿痛',
  '便血',
];

/// 患者语境词（出现这些才算「在说某个患者」，而不是用户自己）。
final RegExp _caseContextPattern = RegExp(
  r'患者|病人|病号|这位|那位|对方|他|她|复诊|来看|又来|主诉|病例|一例',
);

/// 强语境词（有它就不怕句首是「我」：`我复诊的病人头晕` 仍算患者）。
final RegExp _caseStrongContextPattern = RegExp(r'患者|病人|病号|复诊|主诉|病例');

/// 显式换人（`另一个病人` / `换个病人` / `下一位`…）→ 同会话再建一个病例。
final RegExp _caseSwitchPattern = RegExp(
  r'另一个|换个|换一个|下一个|下一位|又来一个|新病人|另一位|又一例|再看一个',
);

/// 句首自称（`我`/`咱`/`本人`）：没有强语境词时，这是用户自己的症状，不建病例。
final RegExp _caseSelfPattern = RegExp(r'^\s*(我|咱|本人)');

/// 病例锚（纯函数的返回值）。
class CaseAnchor {
  const CaseAnchor({required this.anchor, this.switched = false});

  /// 症状锚（取命中的**最长**症状词，更具体也更稳定）。
  final String anchor;

  /// 是否命中显式换人词（`另一个`/`换个`…）。
  final bool switched;

  @override
  String toString() => 'CaseAnchor($anchor, switched=$switched)';
}

/// 从一条用户消息里抽「病例锚」（对齐 dsh-brain v2.3.3 的 `extractCaseAnchor`）。
///
/// 规则（宁缺毋滥，全部满足才建）：
///   1. 命中至少一个症状词；
///   2. 出现患者语境词；
///   3. 句首是「我/咱/本人」且没有强语境词 → 用户自己的症状，返回 null；
///   4. 锚点取最长的症状词，并标记是否显式换人。
///
/// [symptomTerms] 默认用 [kCaseSymptomTerms]；设置里可改（领域词表）。
CaseAnchor? extractCaseAnchor(
  String? text, {
  List<String> symptomTerms = kCaseSymptomTerms,
}) {
  final source = text ?? '';
  if (source.trim().isEmpty) return null;
  final symptoms = <String>[
    for (final term in symptomTerms)
      if (term.isNotEmpty && source.contains(term)) term,
  ];
  if (symptoms.isEmpty) return null;
  if (!_caseContextPattern.hasMatch(source)) return null;
  final strong = _caseStrongContextPattern.hasMatch(source);
  if (!strong && _caseSelfPattern.hasMatch(source)) return null;
  symptoms.sort((left, right) => right.length.compareTo(left.length));
  return CaseAnchor(
    anchor: symptoms.first,
    switched: _caseSwitchPattern.hasMatch(source),
  );
}

/// 解析设置里的自定义症状词表（换行 / 逗号 / 顿号 / 分号 / 空白分隔）。
///
/// 空输入回落到 [kCaseSymptomTerms]（默认词表）。
List<String> parseCaseSymptomTerms(String? raw) {
  final text = (raw ?? '').trim();
  if (text.isEmpty) return kCaseSymptomTerms;
  final parts = <String>[];
  final seen = <String>{};
  for (final part in text.split(RegExp(r'[\n,，、;；\s]+'))) {
    final term = part.trim();
    if (term.isEmpty || !seen.add(term)) continue;
    parts.add(term);
  }
  return parts.isEmpty ? kCaseSymptomTerms : List<String>.unmodifiable(parts);
}

/// 把文本压成一行（用于事实/片段展示）。
String flattenText(String? text, {int maxChars = 120}) {
  final flat = (text ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (flat.length <= maxChars) return flat;
  return '${flat.substring(0, maxChars - 1)}…';
}

/// 去掉名字末尾的敬称（只去多字敬称）。
String stripHonorific(String name) {
  var value = name.trim();
  for (final honorific in _honorifics) {
    if (honorific.length < 2) continue;
    if (value.length > honorific.length && value.endsWith(honorific)) {
      value = value.substring(0, value.length - honorific.length);
      break;
    }
  }
  return value;
}

bool _isCleanName(String candidate) {
  if (candidate.isEmpty) return false;
  for (final char in candidate.split('')) {
    if (_stopNameChars.contains(char)) return false;
  }
  return !_notNames.contains(candidate);
}

/// 候选名是否可接受（对齐 dsh-brain v2.3.1 的 `isAcceptableName`）。
///
/// 规则：长度 2..12；不是停用词/量词/代词；不含常用虚词字；首字不是数量/指示字；
/// 不是纯数字。**不在这里强制姓氏**——项目/宠物名字本来就不带姓；人名的姓氏要求
/// 由 `pickEntityName` 和身份前缀/敬称两条规则分别加。
bool isAcceptableName(String name, {String kind = 'person'}) {
  final value = name.trim();
  if (value.length < 2 || value.length > _maxNameChars) return false;
  if (_notNames.contains(value) || _badNames.contains(value)) return false;
  if (RegExp(r'^[\d.]+$').hasMatch(value)) return false;
  if (_quantityHeadChars.contains(value[0])) return false;
  for (final char in value.split('')) {
    if (_stopNameChars.contains(char)) return false;
  }
  return true;
}

/// 从一段连续字符里挑一个像名字的片段。
///
/// 中文没分隔符，`患者张三主诉咳嗽` 取 3 字会变成「张三主」；所以**优先 2 字**
/// （姓 + 单名，多数情况），3 字只在复姓或「姓 + 多字敬称」（王先生）时启用。
/// 好处是**同一个人每次都会被截成同样的名字**，档案不会裂。
String pickEntityName(String raw, {bool requireSurname = true}) {
  final text = raw;
  if (text.isEmpty) return '';

  if (requireSurname) {
    // 1) 姓 + 多字敬称：王先生 / 李女士
    for (final honorific in _honorifics) {
      if (honorific.length < 2) continue;
      if (_surnames.contains(text[0]) && text.startsWith(honorific, 1)) {
        return text.substring(0, 1 + honorific.length);
      }
    }
    // 2) 复姓 + 单名：欧阳明
    for (final compound in _compoundSurnames) {
      if (!text.startsWith(compound)) continue;
      if (text.length < compound.length + 1) continue;
      final candidate = text.substring(0, compound.length + 1);
      if (_isCleanName(candidate)) return candidate;
    }
    // 3) 姓 + 单名：张三
    if (text.length >= 2 && _surnames.contains(text[0])) {
      final candidate = text.substring(0, 2);
      if (_isCleanName(candidate)) return candidate;
    }
    // 4) 不再做单字兜底：`病人好多了` 会把「好」当患者名，宁可抽不出。
    return '';
  }

  // 项目/宠物：2 字优先，其次 3 字，再退单字。
  for (final length in <int>[2, 3]) {
    if (text.length >= length) {
      final candidate = text.substring(0, length);
      if (_isCleanName(candidate)) return candidate;
    }
  }
  // 项目/宠物也不取单字（`项目一起做` 会被截成「一」这类量词）。
  return '';
}

/// 一个候选对象（抽取结果）。
class EntityCandidate {
  const EntityCandidate({required this.kind, required this.name});

  /// `patient` / `client` / `project` / `pet` / `person`。
  final String kind;

  final String name;

  @override
  String toString() => '$kind:$name';
}

/// 从一句话里抽候选对象（规则；只认明确信号）。
List<EntityCandidate> extractEntityCandidates(String text) {
  final source = text;
  if (source.trim().isEmpty) return const <EntityCandidate>[];
  final found = <String, EntityCandidate>{};

  void add(String kind, String name) {
    final clean = name.replaceAll(RegExp(r'\s+'), '').trim();
    // 统一白名单：长度/停用词/量词代词/虚词字/数量指示字，一关不过就不建号。
    if (!isAcceptableName(clean, kind: kind)) return;
    final key = '$kind:$clean';
    found.putIfAbsent(key, () => EntityCandidate(kind: kind, name: clean));
  }

  // 1) 身份前缀：患者张三 / 病人：李姐 / 客户王先生
  final prefixPattern = RegExp(
    r'(患者|病人|病号|客户|来访者|案主|项目|宠物)\s*[:：]?\s*([\u4e00-\u9fa5A-Za-z][\u4e00-\u9fa5A-Za-z0-9]{1,11})',
  );
  for (final match in prefixPattern.allMatches(source)) {
    final kind = kEntityKindByPrefix[match.group(1)] ?? 'person';
    final requireSurname =
        kind == 'patient' || kind == 'client' || kind == 'person';
    final name = pickEntityName(
      match.group(2) ?? '',
      requireSurname: requireSurname,
    );
    if (name.isNotEmpty) add(kind, name);
  }

  // 2) 敬称后缀：张三先生 / 李姐（前缀已抓到的会去重）
  const prefixChars = '患者病人号客户来访案主项目宠物';
  final suffixPattern = RegExp(
    r'([\u4e00-\u9fa5]{2,3})(先生|女士|老师|阿姨|叔叔|伯伯|婶婶|大姐|大哥)',
  );
  for (final match in suffixPattern.allMatches(source)) {
    final candidate = match.group(1) ?? '';
    if (candidate.isEmpty) continue;
    final start = match.start;
    // 紧跟身份前缀、或本身以身份字开头（「客户王先生」）时交给规则 1，
    // 否则会被抽成「户王」「客户王」这种假名字。
    if (prefixChars.contains(candidate[0])) continue;
    if (start > 0 && prefixChars.contains(source[start - 1])) continue;
    // 人名必须以常见姓氏开头（`这位大姐` 不能被抽成「这位」），并且过统一白名单。
    if (!_surnames.contains(candidate[0])) continue;
    if (!isAcceptableName(candidate)) continue;
    add('person', candidate);
  }

  return found.values.toList(growable: false);
}

/// 实体名归一化（比较/去重用）：去空白与包裹引号，小写。
String normalizeEntityName(String name) => name
    .replaceAll(RegExp(r'\s+'), '')
    .replaceAll(RegExp(r'''[「」“”'"《》()（）]'''), '')
    .trim()
    .toLowerCase();

/// 类型的中文名（渲染用）。
String kindLabelOf(String kind) {
  switch (kind) {
    case 'patient':
      return '患者';
    case 'client':
      return '客户';
    case 'project':
      return '项目';
    case 'pet':
      return '宠物';
    case 'person':
      return '人物';
    // v2.3.3：没有名字、按「症状 + 患者语境」建的匿名病例。
    case 'case':
      return '病例';
    default:
      return '对象';
  }
}

/// 注入用的对象档案视图（由 store 装配，渲染只认这个）。
class EntityProfileView {
  const EntityProfileView({
    required this.name,
    required this.kindLabel,
    this.kind = 'person',
    this.facts = const <EntityFactView>[],
    this.turns = const <EntityTurnView>[],
  });

  final String name;
  final String kindLabel;

  /// 原始 kind（`patient` / `case`…）：渲染需要区分匿名病例的抬头。
  final String kind;

  final List<EntityFactView> facts;
  final List<EntityTurnView> turns;
}

class EntityFactView {
  const EntityFactView({required this.kind, required this.text, this.at});

  final String kind;
  final String text;
  final String? at;
}

class EntityTurnView {
  const EntityTurnView({required this.text, this.at});

  final String text;
  final String? at;
}

/// 相关对象（激活扩散；渲染用）。
class EntityRelatedView {
  const EntityRelatedView({required this.name, this.reason});

  final String name;
  final String? reason;
}

String _shortDate(String? at) {
  if (at == null || at.length < 10) return '';
  return '${at.substring(5, 10)} ';
}

/// 结构化要点里属于「通用/内部」的 kind 不显示标签（这些不是字段）。
const Set<String> _genericFactKinds = <String>{
  '备注',
  'note',
  'mention',
  '其他',
  '其它',
  '',
};

String _factLabelOf(String kind) =>
    _genericFactKinds.contains(kind.trim()) ? '' : kind.trim();

/// 渲染「当前对象」注入段（纯函数）。
///
/// v0.4.53 对齐 dsh-brain v2.3.1：
///   - 结构化要点带类型标签（`- [主诉] 11-26 咳嗽三天`），通用 kind 不显示标签；
///   - 既没有要点也没有轮次的对象**整块跳过**（不再输出空的【当前对象】）；
///   - 超预算按**整行**裁剪，不再字符级切半句。
String renderEntitySection(
  List<EntityProfileView> profiles, {
  int maxChars = 400,
  int turnLimit = 3,
  List<EntityRelatedView> related = const <EntityRelatedView>[],
}) {
  if (profiles.isEmpty) return '';
  final lines = <String>[];
  for (final profile in profiles.take(3)) {
    final factLines = <String>[];
    for (final fact in profile.facts.take(6)) {
      final kindLabel = _factLabelOf(fact.kind);
      final prefix = kindLabel.isEmpty ? '' : '[$kindLabel] ';
      factLines.add(
        '- $prefix${_shortDate(fact.at)}${flattenText(fact.text, maxChars: 80)}',
      );
    }
    final turnLines = <String>[
      for (final turn in profile.turns.take(turnLimit))
        '- ${_shortDate(turn.at)}聊到：${flattenText(turn.text, maxChars: 70)}',
    ];
    if (factLines.isEmpty && turnLines.isEmpty) continue;
    // v2.3.3：匿名病例显示成「未命名患者（病例 · 头晕）」，而不是把症状当人名。
    lines.add(
      profile.kind == 'case'
          ? '【当前对象 · 未命名患者（病例 · ${profile.name}）】'
          : '【当前对象 · ${profile.name}（${profile.kindLabel}）】',
    );
    lines.addAll(factLines);
    lines.addAll(turnLines);
    lines.add('');
  }
  if (related.isNotEmpty) {
    lines.add('【相关对象】');
    for (final item in related.take(3)) {
      final reason = item.reason == null ? '' : '（${item.reason}）';
      lines.add('- ${item.name}$reason');
    }
  }
  final text = lines.join('\n').trim();
  if (text.length <= maxChars) return text;
  // 按整行裁：宁可少一行，也不把一句话切一半。
  final rows = text.split('\n');
  while (rows.isNotEmpty && rows.join('\n').trim().length > maxChars) {
    rows.removeLast();
  }
  return rows.join('\n').trim();
}

// ---------------------------------------------------------------------------
// 睡眠期结构化巩固：抽取 prompt + 解析（纯函数；模型调用由上层负责）
// ---------------------------------------------------------------------------

/// 结构化抽取的 system prompt。
const String kEntityExtractPrompt =
    '你在后台整理一段医患/客户对话里的对象要点。给你若干轮对话和一份已知对象名单。\n'
    '只输出一个 JSON 对象，不要 Markdown：\n'
    '{"entities":[{"name":"张三","facts":[{"kind":"主诉","text":"咳嗽三天，夜间加重"},{"kind":"处方","text":"止嗽散加减"}]}]}\n'
    'kind 只能取：主诉 / 症状 / 辨证 / 治法 / 处方 / 医嘱 / 复诊 / 检查 / 过敏 / 备注。\n'
    '要求：只写对话里明确出现的信息；每条 ≤ 40 字；不确定就不写；\n'
    'name 必须来自给定名单；没有可整理的返回 {"entities":[]}。';

/// 一轮对话（抽取用）。
class ExtractTurn {
  const ExtractTurn({required this.user, required this.assistant});

  final String user;
  final String assistant;
}

/// 组装结构化抽取的 messages。
({String system, String user}) buildEntityExtractMessages({
  List<ExtractTurn> turns = const <ExtractTurn>[],
  List<String> names = const <String>[],
}) {
  final body = <String>['已知对象：${names.join('、')}', '', '对话：'];
  final take = turns.take(12).toList(growable: false);
  for (var index = 0; index < take.length; index++) {
    body.add(
      '${index + 1}. 用户：${flattenText(take[index].user, maxChars: 300)}\n'
      '   助手：${flattenText(take[index].assistant, maxChars: 300)}',
    );
  }
  return (system: kEntityExtractPrompt, user: body.join('\n'));
}

/// 抽取结果里的一个字段。
class ExtractedFact {
  const ExtractedFact({required this.kind, required this.text});

  final String kind;
  final String text;
}

/// 抽取结果里的一个对象。
class ExtractedEntity {
  const ExtractedEntity({required this.name, required this.facts});

  final String name;
  final List<ExtractedFact> facts;
}

/// 解析模型返回的抽取 JSON（失败返回空列表，绝不抛）。
List<ExtractedEntity> parseEntityExtraction(String? text) {
  final raw = (text ?? '').replaceAll(RegExp(r'```[a-zA-Z]*\n?'), '');
  final start = raw.indexOf('{');
  final end = raw.lastIndexOf('}');
  if (start < 0 || end <= start) return const <ExtractedEntity>[];
  Object? decoded;
  try {
    decoded = jsonDecode(raw.substring(start, end + 1));
  } catch (_) {
    return const <ExtractedEntity>[];
  }
  if (decoded is! Map) return const <ExtractedEntity>[];
  final rawEntities = decoded['entities'];
  if (rawEntities is! List) return const <ExtractedEntity>[];
  final out = <ExtractedEntity>[];
  for (final item in rawEntities) {
    if (item is! Map) continue;
    final name = (item['name'] ?? '').toString().trim();
    if (name.isEmpty) continue;
    final rawFacts = item['facts'];
    if (rawFacts is! List) continue;
    final facts = <ExtractedFact>[];
    for (final fact in rawFacts) {
      if (fact is! Map) continue;
      final kindRaw = (fact['kind'] ?? '').toString().trim();
      final kind = kEntityFactKinds.contains(kindRaw) ? kindRaw : '备注';
      final factText = flattenText(
        (fact['text'] ?? '').toString(),
        maxChars: 120,
      );
      if (factText.isEmpty) continue;
      facts.add(ExtractedFact(kind: kind, text: factText));
      if (facts.length >= 8) break;
    }
    if (facts.isNotEmpty) out.add(ExtractedEntity(name: name, facts: facts));
  }
  return out;
}
