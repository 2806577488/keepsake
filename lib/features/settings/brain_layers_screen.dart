import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:keepsake/core/brain/brain_character.dart';
import 'package:keepsake/core/ui/dialog_multiline_field.dart';
import 'package:keepsake/core/brain/brain_entities.dart';
import 'package:keepsake/core/brain/brain_entities_store.dart';
import 'package:keepsake/core/providers.dart';
import 'package:keepsake/core/theme.dart';

import 'character_picker_sheet.dart';
import 'entity_list_screen.dart';

/// 「大脑分层」查看页（v0.4.36）。
///
/// App 里对应 dsh-brain 的命令：
/// - `/brain who` → 角色定义 + 版本历史（这里是「我是谁」区）；
/// - `/brain patient` → 实体档案列表 + 单个对象的要点/最近聊到。
///
/// 只读：不让用户手改模型写出的定义（改了就分不清"长成的"和"被编辑过的"）。
/// 要改人设走角色卡的「人设」字段；要清空重来走删除版本（后续入口）。
class BrainLayersScreen extends ConsumerStatefulWidget {
  const BrainLayersScreen({super.key});

  @override
  ConsumerState<BrainLayersScreen> createState() => _BrainLayersScreenState();
}

class _BrainLayersScreenState extends ConsumerState<BrainLayersScreen> {
  List<CharacterRow> _cards = const <CharacterRow>[];
  String? _selectedId;
  CharacterRow? _card;
  List<CharacterVersionRow> _versions = const <CharacterVersionRow>[];
  List<EntityRow> _entities = const <EntityRow>[];
  bool _loading = true;

  AppDatabase get _db => ref.read(databaseProvider);

  @override
  void initState() {
    super.initState();
    _loadCards();
  }

  Future<void> _loadCards() async {
    try {
      final cards = await _db.allCharacters();
      if (!mounted) return;
      setState(() {
        _cards = cards;
        _selectedId = _selectedId ?? (cards.isEmpty ? null : cards.first.id);
        _loading = false;
      });
      if (_selectedId != null) await _loadLayer(_selectedId!);
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// 打开可搜索的角色选择弹层（v0.4.64：不再把所有卡渲染成 chips）。
  CharacterRow? get _selectedCard {
    for (final CharacterRow card in _cards) {
      if (card.id == _selectedId) return card;
    }
    return _cards.isEmpty ? null : _cards.first;
  }

  Future<void> _pickCard() async {
    final CharacterRow? selected = await showCharacterPicker(
      context,
      cards: _cards,
      selectedId: _selectedId,
    );
    if (selected == null || !mounted) return;
    setState(() => _selectedId = selected.id);
    await _loadLayer(selected.id);
  }

  Future<void> _loadLayer(String characterId) async {
    try {
      final definitionStore = CharacterDefinitionStore(_db);
      final entityStore = BrainEntityStore(_db);
      final card = await definitionStore.get(characterId);
      final versions = await definitionStore.versions(characterId, limit: 10);
      final entities = await entityStore.listForCharacter(characterId);
      if (!mounted) return;
      setState(() {
        _card = card;
        _versions = versions;
        _entities = entities;
      });
    } catch (_) {
      // 读失败保持空态
    }
  }

  /// 弹层内容宽度：按屏幕收窄（360dp 手机上固定 460 会横向溢出）。
  double _dialogWidth(BuildContext context, {double max = 460}) {
    final available = MediaQuery.sizeOf(context).width - 56;
    if (available < 240) return 240;
    return available > max ? max : available;
  }

  Future<void> _showEntity(EntityRow entity) async {
    final store = BrainEntityStore(_db);
    EntityProfileView? profile;
    try {
      profile = await store.profile(
        characterId: entity.characterId,
        entityId: entity.id,
        factLimit: 12,
        turnLimit: 6,
      );
    } catch (_) {
      profile = null;
    }
    if (!mounted) return;
    final s = KeepsakeSkinColors.of(context);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: s.rSheet),
        title: Text('${entity.name}（${kindLabelOf(entity.kind)}）'),
        content: SizedBox(
          width: _dialogWidth(dialogContext),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.6,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (profile == null || profile.facts.isEmpty)
                    const Text('还没有整理出要点。聊到之后后台会自动补。')
                  else
                    for (final fact in profile.facts)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Text('· [${fact.kind}] ${fact.text}'),
                      ),
                  if (profile != null && profile.turns.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Text(
                      '最近聊到',
                      style: Theme.of(dialogContext).textTheme.bodySmall,
                    ),
                    for (final turn in profile.turns)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text('· ${turn.text}'),
                      ),
                  ],
                ],
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            style: TextButton.styleFrom(
              minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
            ),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _showVersions() async {
    final s = KeepsakeSkinColors.of(context);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: s.rSheet),
        title: const Text('版本历史'),
        content: SizedBox(
          width: _dialogWidth(dialogContext),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.6,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_versions.isEmpty) const Text('还没有写过版本。'),
                  for (final version in _versions)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        'v${version.version} · ${version.reason} · '
                        '${version.createdAt.toString().substring(0, 16)}\n'
                        '${version.definition}',
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            style: TextButton.styleFrom(
              minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
            ),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = KeepsakeSkinColors.of(context);
    final theme = Theme.of(context);
    // v2.3.3：病例开关/词表在设置里改，这里 watch 才能即时反映。
    final brainSettings = ref.watch(settingsProvider);
    final card = _card;
    final definition = (card?.definition ?? '').trim();
    return Scaffold(
      appBar: AppBar(title: const Text('大脑分层')),
      body: SafeArea(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.only(bottom: 32),
                children: [
                  // v0.4.64：只显示当前角色一行；点击打开可搜索的虚拟列表弹层。
                  // 以前把所有卡摊成 chips，3000+ 张会直接卡死。
                  if (_cards.length > 1)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                      child: ListTile(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                        ),
                        shape: RoundedRectangleBorder(borderRadius: s.rCard),
                        tileColor: s.c.high,
                        leading: CircleAvatar(
                          child: Text(
                            (_selectedCard?.emoji ?? '🤖').trim().isEmpty
                                ? '🤖'
                                : _selectedCard!.emoji,
                          ),
                        ),
                        title: Text(
                          displayNameOf(_selectedCard!),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text('共 ${_cards.length} 张角色卡 · 点击切换'),
                        trailing: const Icon(Icons.unfold_more),
                        onTap: _pickCard,
                      ),
                    ),
                  _sectionTitle('角色 · 我是谁', theme),
                  if (definition.isEmpty)
                    const ListTile(
                      leading: Icon(Icons.person_search_outlined),
                      title: Text('还没写过'),
                      subtitle: Text('再聊几轮（或第一次后台整理后）会自动写第一版'),
                    )
                  else ...[
                    ListTile(
                      leading: const Icon(Icons.badge_outlined),
                      title: Text('v${card!.definitionVersion} 的定义'),
                      subtitle: Text(
                        '${card.definitionSource == 'fallback' ? '规则兜底' : '模型写的'} · '
                        '点开看版本历史',
                      ),
                      onTap: _showVersions,
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Text(
                        definition,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: s.c.onV,
                        ),
                      ),
                    ),
                  ],
                  _sectionTitle('实体 · 说到谁', theme),
                  if (_entities.isEmpty)
                    const ListTile(
                      leading: Icon(Icons.pets_outlined),
                      title: Text('还没有对象档案'),
                      subtitle: Text('对话里出现「患者某某」「客户某某」这类明确称呼时会自动建'),
                    )
                  else ...[
                    // v0.4.66：只直出最近 20 条，更多进全量页（虚拟列表 + 搜索）。
                    for (final entity in _entities.take(20))
                      ListTile(
                        leading: Icon(_iconOf(entity.kind)),
                        title: Text(entity.name),
                        subtitle: Text(kindLabelOf(entity.kind)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _showEntity(entity),
                      ),
                    if (_entities.length > 20)
                      ListTile(
                        leading: const Icon(Icons.list_alt_outlined),
                        title: Text('查看全部 ${_entities.length} 个实体'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => EntityListScreen(
                              entities: _entities,
                              onOpen: _showEntity,
                            ),
                          ),
                        ),
                      ),
                  ],
                  _sectionTitle('病例 · 没有名字也能认人', theme),
                  SwitchListTile(
                    secondary: const Icon(Icons.medical_information_outlined),
                    title: const Text('匿名病例'),
                    subtitle: const Text(
                      '没有患者姓名时，按「症状 + 患者语境」在本会话建一个匿名对象；'
                      '后来知道名字会自动并入具名对象',
                    ),
                    value: brainSettings.caseAnchorEnabled,
                    onChanged: (value) => _setCaseAnchorEnabled(value),
                  ),
                  ListTile(
                    leading: const Icon(Icons.list_alt_outlined),
                    title: const Text('症状词表'),
                    subtitle: Text(
                      _caseTermsPreview(brainSettings),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: _editCaseSymptomTerms,
                  ),
                  _sectionTitle('记忆 · 事实按作用域注入', theme),
                  SwitchListTile(
                    secondary: const Icon(Icons.filter_alt_outlined),
                    title: const Text('事实作用域过滤'),
                    subtitle: const Text(
                      '只注入「全局画像 + 本会话 + 当前对象」的事实；关掉退回全池（排障用，别长期关）',
                    ),
                    value: brainSettings.factScopeFilter,
                    onChanged: (value) => _setFactScopeFilter(value),
                  ),
                  _sectionTitle('规范 · 我是怎么答的', theme),
                  ListTile(
                    leading: const Icon(Icons.policy_outlined),
                    title: const Text('专业规范'),
                    subtitle: Text(
                      _specialtyPreview,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
      ),
    );
  }

  String get _specialtyPreview {
    final text = ref.read(settingsProvider).specialtyRules.trim();
    return text.isEmpty ? '还没写（设置 → 对话默认里可编辑）' : text;
  }

  // -------------------------------------------------------------------------
  // v2.3.3 匿名病例：开关 + 症状词表（设置里能改、改了生效）
  // -------------------------------------------------------------------------

  Future<void> _setCaseAnchorEnabled(bool enabled) async {
    await ref.read(settingsProvider.notifier).setCaseAnchorEnabled(enabled);
  }

  /// v0.4.55：事实作用域过滤开关（默认开；关掉退回全池，排障用）。
  Future<void> _setFactScopeFilter(bool enabled) async {
    await ref.read(settingsProvider.notifier).setFactScopeFilter(enabled);
  }

  /// 词表说明：默认词表 / 自定义词表（末尾有「显示前几个」）。
  String _caseTermsPreview(Settings settings) {
    final raw = settings.caseSymptomTerms.trim();
    if (raw.isEmpty) {
      return '默认词表（${kCaseSymptomTerms.length} 个通用症状词）· 点开可追加';
    }
    final terms = parseCaseSymptomTerms(raw);
    final head = terms.take(6).join('、');
    return '自定义 ${terms.length} 个词：$head${terms.length > 6 ? '…' : ''}';
  }

  Future<void> _editCaseSymptomTerms() async {
    final settings = ref.read(settingsProvider);
    final controller = TextEditingController(text: settings.caseSymptomTerms);
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        final s = KeepsakeSkinColors.of(dialogContext);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          scrollable: true,
          title: const Text('病例症状词表'),
          content: SizedBox(
            width: _dialogWidth(dialogContext),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '用户说不清患者名字时，App 靠「症状词 + 患者语境」认人。'
                  '默认是通用词表（头晕/咳嗽/失眠…）；这里填你们科室常用的说法，'
                  '换行或逗号分隔。留空 = 用默认词表。',
                  style: Theme.of(dialogContext).textTheme.bodySmall,
                ),
                const SizedBox(height: 10),
                DialogMultilineField(
                  controller: controller,
                  hintText: '每行一个词，例如：\n头晕\n胃胀',
                ),
                const SizedBox(height: 8),
                Text(
                  '示例：\n'
                  '头晕、头痛、咳嗽、发烧、胃胀、腹痛、失眠、乏力\n'
                  '（留空则使用内置 ${kCaseSymptomTerms.length} 个通用词）',
                  style: Theme.of(dialogContext).textTheme.bodySmall
                      ?.copyWith(color: s.c.onV),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () =>
                  Navigator.of(dialogContext).pop(controller.text.trim()),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );
    if (result == null || !mounted) return;
    await ref.read(settingsProvider.notifier).setCaseSymptomTerms(result);
  }

  Widget _sectionTitle(String text, ThemeData theme) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 20, 16, 6),
    child: Text(
      text,
      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
    ),
  );

  IconData _iconOf(String kind) {
    switch (kind) {
      case 'patient':
        return Icons.local_hospital_outlined;
      case 'client':
        return Icons.business_center_outlined;
      case 'project':
        return Icons.folder_outlined;
      case 'pet':
        return Icons.pets_outlined;
      default:
        return Icons.person_outline;
    }
  }
}
