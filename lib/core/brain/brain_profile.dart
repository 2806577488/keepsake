/// App 内「自带大脑」的**规范层**（v0.4.35，移植自 dsh-brain 的 `role.js`）。
///
/// 定位：规范是**人与领域**的静态约定（"这个 App 是干什么的、怎么答、红线在哪"），
/// 和「角色」（模型从对话里长出来的自我定义）是两层东西：
/// - 规范：稳定、可审阅、由用户写；放 system prompt；
/// - 角色：慢变、由模型写；session 首次整理后 bootstrap（见 character_service）。
///
/// 这里存的是用户自己写的一段自由文本，渲染成固定标题的段落注入。
///
/// **v0.4.55 改动（对齐 dsh-brain v2.3.1 的 `role.js`）：**
/// 旧实现是"整段文本 + 字符级截断"——超预算时直接在 `maxChars` 处切一刀，
/// 会把用户的「红线」切成半句、甚至整段切掉（"红线永不丢"名不副实）。
/// 现在改成**按块/按行收缩**：
/// 1. 按标题行切块（`【…】`、Markdown `##`、以及单独写成一行/条目的 `红线：…`）；
/// 2. 超预算时按固定顺序丢：画像/偏好/习惯/擅长 → 规范/规则（每次都丢最靠后的
///    **整行**，绝不切半句）→ 红线永不丢；
/// 3. 如果只剩红线仍超预算，允许超出（宁可不注入别的，也不动红线）；
/// 4. 不做任何字符级 `substring` 截断。
library;

/// 注入段的标题（测试与文档共用这一个常量，别在两处写死）。
const String kSpecialtySectionTitle = '【专业规范】';

/// 默认预算：规范是自己写的，太长会挤掉别的段（只算正文，不含标题行）。
const int kSpecialtyMaxChars = 1200;

/// 正文预算下限：配置成极小的值也不会把正文压成 0 长度。
const int _kMinContentBudget = 32;

/// 红线类标题/行首关键词：这些块**永不丢弃、永不切半句**。
const List<String> _kRedlineKeywords = <String>['红线', '禁忌', '禁止'];

/// 画像类标题关键词：预算不够时**最先丢**（这些是软偏好，不是硬约束）。
const List<String> _kProfileKeywords = <String>[
  '画像',
  '偏好',
  '习惯',
  '擅长',
  '风格',
  '语气',
  '沟通',
  '个人信息',
];

/// 标题行：`【…】` 独占一行，或 Markdown 的 `#`~`######` 标题。
final RegExp _headingPattern = RegExp(r'^\s*(?:【[^】]*】|#{1,6}\s+.*)\s*$');

/// 把「红线」单独写成一行/一条的情况：`红线：xxx` / `- 红线：xxx` / `1. 红线 xxx`。
final RegExp _redlineLinePattern =
    RegExp(r'^\s*(?:[-*·]\s*|\d+[.、]\s*)?红线\s*[:：]?');

/// 一个可收缩的文本块：标题行（可能为空）+ 若干正文行。
class _Block {
  _Block(this.heading, this.lines, this.kind);

  final String? heading;
  final List<String> lines;
  final _BlockKind kind;
}

/// 块的收缩优先级：红线最硬，规范次之，画像最软。
enum _BlockKind { profile, rule, redline }

bool _isHeading(String line) => _headingPattern.hasMatch(line);

bool _isRedlineLine(String line) => _redlineLinePattern.hasMatch(line);

/// 按标题判断块类型：红线 > 画像 > 规范（未知标题按规范处理，宁可晚丢也不误丢红线）。
_BlockKind _kindOfHeading(String heading) {
  if (_kRedlineKeywords.any(heading.contains)) return _BlockKind.redline;
  if (_kProfileKeywords.any(heading.contains)) return _BlockKind.profile;
  return _BlockKind.rule;
}

/// 把自由文本切块。
///
/// - `【…】` / `## …` 开新块；
/// - 单独一行的 `红线：…` 也开新块（它自己就是标题行，永不丢），
///   其后没有标题的续行另起一个"规范"块；
/// - 第一个标题之前的正文属于"无标题规范块"（预算不够时按规范类最后丢）。
List<_Block> _parseBlocks(String text) {
  final lines = text.split('\n');
  final blocks = <_Block>[];
  _Block? current;
  for (final line in lines) {
    if (_isHeading(line)) {
      current = _Block(line.trim(), <String>[], _kindOfHeading(line));
      blocks.add(current);
      continue;
    }
    if (_isRedlineLine(line)) {
      // 红线行独立成块：heading 保留原文（含条目符号），正文为空。
      blocks.add(_Block(line.trim(), <String>[], _BlockKind.redline));
      current = _Block(null, <String>[], _BlockKind.rule);
      blocks.add(current);
      continue;
    }
    if (current == null) {
      current = _Block(null, <String>[], _BlockKind.rule);
      blocks.add(current);
    }
    current.lines.add(line);
  }
  return blocks;
}

/// 渲染块列表：标题行原样 + 正文行；压缩多余空行，去掉首尾空行。
String _renderBlocks(List<_Block> blocks) {
  final out = <String>[];
  for (final block in blocks) {
    final heading = block.heading;
    if (heading != null) out.add(heading);
    out.addAll(block.lines);
  }
  final compact = <String>[];
  for (final line in out) {
    final blank = line.trim().isEmpty;
    if (blank && (compact.isEmpty || compact.last.trim().isEmpty)) continue;
    compact.add(line.trimRight());
  }
  while (compact.isNotEmpty && compact.last.trim().isEmpty) {
    compact.removeLast();
  }
  return compact.join('\n');
}

bool _hasDroppableContent(_Block block) =>
    block.lines.isNotEmpty || block.heading != null;

/// 找"下一个该丢的块"：先画像类（从后往前），再规范类（从后往前）；红线永不返回。
_Block? _lastDroppable(List<_Block> blocks) {
  for (var index = blocks.length - 1; index >= 0; index -= 1) {
    final block = blocks[index];
    if (block.kind == _BlockKind.profile && _hasDroppableContent(block)) {
      return block;
    }
  }
  for (var index = blocks.length - 1; index >= 0; index -= 1) {
    final block = blocks[index];
    if (block.kind == _BlockKind.rule && _hasDroppableContent(block)) {
      return block;
    }
  }
  return null;
}

/// 收缩到预算内：每次丢最靠后的**一整行**（行删光后丢整个块头），绝不切半句。
String _shrinkBlocks(List<_Block> blocks, int budget) {
  var content = _renderBlocks(blocks);
  var guard = 0;
  while (content.length > budget && guard < 10000) {
    guard += 1;
    final before = content.length;
    final target = _lastDroppable(blocks);
    if (target == null) break;
    if (target.lines.isNotEmpty) {
      target.lines.removeLast();
    } else {
      blocks.remove(target);
    }
    content = _renderBlocks(blocks);
    if (content.length >= before && target.lines.isNotEmpty) {
      // 删到的是空行（渲染时被压掉了，长度没变）：把这块剩余行清空，避免死循环。
      target.lines.clear();
      content = _renderBlocks(blocks);
    }
  }
  return content;
}

/// 把「专业规范」文本渲染成注入段（纯函数）。
///
/// - 空 / 全空白 → 返回空串（不注入、不占 token）；
/// - 预算按**正文**算（不含标题行）；超预算按块/按行收缩，红线永不丢；
/// - 剩余内容为空（连规范/画像都放不下）→ 返回空串，不注入一个只有标题的空段。
String renderSpecialtySection(String? rules, {int maxChars = kSpecialtyMaxChars}) {
  final source = (rules ?? '')
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .trim();
  if (source.isEmpty) return '';
  final budget = maxChars < _kMinContentBudget ? _kMinContentBudget : maxChars;
  final blocks = _parseBlocks(source);
  final content = _shrinkBlocks(blocks, budget);
  if (content.isEmpty) return '';
  return '$kSpecialtySectionTitle\n$content';
}
