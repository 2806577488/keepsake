/// Keepsake（留声）— 文游插件主页面。
///
/// 文游是 App 的**独立可选插件**（默认关，见 `docs/story-plugin-2026-12-10.md`）：
/// 「角色怎么说、信什么」由它负责；「记得什么」仍然只属于大脑（brain），
/// 这里只通过 `StoryBrainPort` **只读**取用大脑数据，不写回、不混表。
///
/// 页面结构：
///   1. 剧情列表 / 当前故事（story）；
///   2. 演员卡：绑定一张普通角色卡（= 记忆隔离域，只读）；
///   3. 信念 B：新增 / 修正（`supersededBy` 链，旧行不删）；
///   4. 词汇 V：新增 / 批准（`model_proposed` 必须批准后才可注入）；
///   5. 声音检查：对一份草稿给出 4 类确定性观测（词表外 / 自引 / 比喻保留 / 小齿判定）；
///   6. 小齿评测：内置 5 情境 × 3 候选首句，显示 pass rate 与每情境判定明细。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:keepsake/core/brain/brain_store.dart';
import 'package:keepsake/core/characters/character_service.dart';
import 'package:keepsake/core/providers.dart';
import 'package:keepsake/core/story/story_brain_port.dart';
import 'package:keepsake/core/story/story_store.dart';
import 'package:keepsake/core/story/story_voice.dart';
import 'package:keepsake/core/story/story_voice_fixture.dart';
import 'package:keepsake/core/ui/toast.dart';

/// 文游主页面。
class StoryScreen extends ConsumerStatefulWidget {
  const StoryScreen({super.key});

  @override
  ConsumerState<StoryScreen> createState() => _StoryScreenState();
}

/// 一次「草稿声音检查」的 4 类观测。
class _DraftCheck {
  const _DraftCheck({
    required this.outOfVocab,
    required this.selfQuote,
    required this.metaphor,
    required this.verdict,
  });

  /// ① 词表外关键术语。
  final List<String> outOfVocab;

  /// ② 与本次会话此前草稿的最大 n-gram 重叠。
  final double selfQuote;

  /// ③ 摘要/草稿保留原文比喻词的比例（0..1）。
  final double metaphor;

  /// ④ 小齿判定（dead / fake_alive / alive）。
  final WenyouVerdict verdict;
}

class _StoryScreenState extends ConsumerState<StoryScreen> {
  StoryStore? _store;
  StorySnapshot _snap = StorySnapshot.empty;
  List<CharacterSummary> _cards = const <CharacterSummary>[];
  bool _loading = true;

  final TextEditingController _draft = TextEditingController();
  final TextEditingController _keyTerms = TextEditingController();
  final List<String> _previousDrafts = <String>[];
  _DraftCheck? _check;
  String _brainSample = '';
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    _store = ref.read(storyStoreProvider);
    _reload();
  }

  @override
  void dispose() {
    _draft.dispose();
    _keyTerms.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<StoryStore>(storyStoreProvider, (
      StoryStore? previous,
      StoryStore next,
    ) {
      if (identical(previous, next)) return;
      _store = next;
      _reload();
    });
    final bool enabled = ref.watch(
      settingsProvider.select((Settings settings) => settings.storyModeEnabled),
    );
    final ThemeData theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(title: const Text('文游')),
      body: !enabled
          ? _DisabledHint(theme: theme)
          : _loading
          ? const Center(child: CircularProgressIndicator())
          : _buildBody(theme),
    );
  }

  Widget _buildBody(ThemeData theme) {
    final StoryDoc? story = _snap.currentStory;
    final StoryCastBinding? cast = _snap.castOf(story?.id);
    final List<WenyouBelief> beliefs = _snap.activeBeliefs(cast?.characterId);
    final List<WenyouBelief> allBeliefs = _snap.allBeliefs(cast?.characterId);
    final List<WenyouVocabulary> vocabulary = _snap.vocabularyOf(
      cast?.characterId,
    );
    final List<StoryPendingCandidate> pending = <StoryPendingCandidate>[
      for (final StoryPendingCandidate row
          in _snap.pendingOf(story?.id ?? ''))
        if (cast == null || row.characterId == cast.characterId) row,
    ];
    final WenyouFixtureReport teeth = builtinWenyouVoiceReport;

    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: <Widget>[
        _Section(
          title: '剧情',
          trailing: TextButton.icon(
            onPressed: _createStory,
            icon: const Icon(Icons.add, size: 18),
            label: const Text('新建'),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (_snap.stories.isEmpty)
                const Text('还没有剧情。点「新建」写一个标题即可开始；数据存在本机独立目录。')
              else ...<Widget>[
                DropdownButtonFormField<String>(
                  initialValue: story?.id,
                  decoration: const InputDecoration(labelText: '当前故事'),
                  items: <DropdownMenuItem<String>>[
                    for (final StoryDoc item in _snap.stories)
                      DropdownMenuItem<String>(
                        value: item.id,
                        child: Text(
                          item.title.isEmpty ? item.id : item.title,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (String? id) => _selectStory(id),
                ),
                if (story != null) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(
                    story.scene.isEmpty ? '（场景未设置）' : story.scene,
                    style: theme.textTheme.bodyMedium,
                  ),
                  Wrap(
                    spacing: 8,
                    children: <Widget>[
                      TextButton(
                        onPressed: () => _editScene(story),
                        child: const Text('编辑场景'),
                      ),
                      TextButton(
                        onPressed: () => _deleteStory(story),
                        child: Text(
                          '删除剧情',
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ],
          ),
        ),
        _Section(
          title: '演员卡（只读 brain）',
          child: story == null
              ? const Text('先建一个剧情，再绑定演员卡。')
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (cast == null)
                      const Text('未绑定。演员卡必须是普通角色卡：同一张卡共享一份记忆，不同卡互不可见。')
                    else
                      Text(
                        '已绑定：${cast.roleName.isEmpty ? _cardNameOf(cast.characterId) : cast.roleName}'
                        '（characterId: ${cast.characterId}）',
                      ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      children: <Widget>[
                        FilledButton.tonal(
                          onPressed: _cards.isEmpty
                              ? null
                              : () => _bindCast(story),
                          child: Text(cast == null ? '绑定演员卡' : '更换演员卡'),
                        ),
                        if (cast != null)
                          TextButton(
                            onPressed: () => _unbindCast(story),
                            child: const Text('解绑'),
                          ),
                      ],
                    ),
                    if (_cards.isEmpty)
                      const Padding(
                        padding: EdgeInsets.only(top: 4),
                        child: Text('还没有普通角色卡；先在 App 的会话/角色里建一张。'),
                      ),
                  ],
                ),
        ),
        _Section(
          title: '信念 B（她以为，可错）',
          trailing: TextButton.icon(
            onPressed: cast == null ? null : _addBelief,
            icon: const Icon(Icons.add, size: 18),
            label: const Text('新增'),
          ),
          child: cast == null
              ? const Text('绑定演员卡后，信念按角色卡隔离（不会跨角色）。')
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    if (beliefs.isEmpty)
                      const Text('还没有信念。每条信念必须挂一个 anchor（抽象必须挂物）。')
                    else
                      for (final WenyouBelief belief in beliefs)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(belief.statement),
                          subtitle: Text(
                            'anchor: ${belief.anchor}'
                            '${belief.topic.isEmpty ? '' : ' · topic: ${belief.topic}'}'
                            ' · 确信 ${(belief.confidence * 100).round()}%'
                            ' · ${belief.narrative ? '叙事态' : '通用'}',
                          ),
                          trailing: TextButton(
                            onPressed: () => _reviseBelief(belief),
                            child: const Text('修正'),
                          ),
                        ),
                    if (allBeliefs.length > beliefs.length)
                      Text(
                        '历史版本 ${allBeliefs.length - beliefs.length} 条（旧行不删，`/brain` 与 UI 都不注入已修正旧行）',
                        style: theme.textTheme.bodySmall,
                      ),
                  ],
                ),
        ),
        _Section(
          title: '词汇 V（她自己的说法）',
          trailing: TextButton.icon(
            onPressed: cast == null ? null : _addVocabulary,
            icon: const Icon(Icons.add, size: 18),
            label: const Text('新增'),
          ),
          child: cast == null
              ? const Text('绑定演员卡后，词表按角色卡隔离。')
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    if (vocabulary.isEmpty)
                      const Text('还没有词。只收关键概念（2–24 字）；模型提议的词要批准后才可注入。')
                    else
                      for (final WenyouVocabulary entry in vocabulary)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(entry.term),
                          subtitle: Text(
                            '${entry.approved ? '已批准' : '未批准'} · '
                            '${WenyouVocabulary.originName(entry.origin)}'
                            '${entry.definition.isEmpty ? '' : ' · ${entry.definition}'}',
                          ),
                          trailing: entry.approved
                              ? null
                              : TextButton(
                                  onPressed: () =>
                                      _approveVocabulary(entry.term),
                                  child: const Text('批准'),
                                ),
                        ),
                  ],
                ),
        ),
        _Section(
          title: '待批准（模型抽取的候选）',
          trailing: pending.isEmpty
              ? null
              : Text(
                  '${pending.length} 条',
                  style: theme.textTheme.bodySmall,
                ),
          child: pending.isEmpty
              ? const Text('暂无候选。开启「自动抽取候选」后，叙事态每 N 轮会抽一次；候选必须你批准才会参与注入。')
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (final StoryPendingCandidate item in pending)
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          item.isBelief ? '信念：${item.statement}' : '词：${item.term}',
                        ),
                        subtitle: Text(
                          item.isBelief
                              ? 'anchor: ${item.anchor} · 确信 ${(item.confidence * 100).round()}%'
                              : '${item.definition.isEmpty ? '（无解释）' : item.definition}'
                                    ' · 来源 ${WenyouVocabulary.originName(item.origin)}',
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            TextButton(
                              onPressed: () => _approvePending(item),
                              child: const Text('批准'),
                            ),
                            IconButton(
                              tooltip: '丢弃',
                              icon: const Icon(Icons.close, size: 18),
                              onPressed: () => _rejectPending(item),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
        ),
        _Section(
          title: '声音检查（确定性，不调模型）',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                controller: _draft,
                minLines: 2,
                maxLines: 4,
                decoration: const InputDecoration(
                  labelText: '草稿（角色的一句/一段话）',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 6),
              TextField(
                controller: _keyTerms,
                decoration: const InputDecoration(
                  labelText: '公共术语表（逗号分隔，可留空）',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              FilledButton.tonal(
                onPressed: cast == null || _checking ? null : _runVoiceCheck,
                child: Text(_checking ? '检查中…' : '检查这段草稿'),
              ),
              if (_brainSample.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '比喻保留的原文样本（只读 brain）：${_brainSample.length > 60 ? '${_brainSample.substring(0, 60)}…' : _brainSample}',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              if (_check != null) _DraftCheckView(check: _check!, theme: theme),
            ],
          ),
        ),
        _Section(
          title: '小齿评测',
          trailing: TextButton(
            onPressed: () => showWenyouTeethDialog(context, teeth),
            child: const Text('全部情境明细'),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '通过 ${teeth.passRateText} · 判定一致 ${teeth.matched}/${teeth.candidates}'
                '${teeth.pass ? ' · 整体通过' : ' · 整体未通过'}',
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 4),
              for (final WenyouScenarioReport row in teeth.rows)
                Text(
                  '${row.mismatches == 0 ? '✓' : '✗'} ${row.title}：'
                  'alive ${row.aliveCount} · 不一致 ${row.mismatches}',
                  style: theme.textTheme.bodySmall,
                ),
            ],
          ),
        ),
      ],
    );
  }

  // --- 数据加载 -----------------------------------------------------------

  Future<void> _reload() async {
    final StoryStore? store = _store;
    if (!mounted) return;
    setState(() => _loading = true);
    if (store == null) {
      setState(() => _loading = false);
      return;
    }
    StorySnapshot snap = StorySnapshot.empty;
    List<CharacterSummary> cards = const <CharacterSummary>[];
    try {
      snap = await store.load();
      cards = await CharacterService(ref.read(databaseProvider)).list();
    } catch (_) {
      // 读失败：保持空数据，不崩（brain 关掉时也能进来）。
    }
    if (!mounted) return;
    setState(() {
      _snap = snap;
      _cards = cards;
      _loading = false;
    });
    await _loadBrainSample();
  }

  Future<void> _loadBrainSample() async {
    final StoryDoc? story = _snap.currentStory;
    final StoryCastBinding? cast = _snap.castOf(story?.id);
    if (cast == null) {
      if (mounted) setState(() => _brainSample = '');
      return;
    }
    String sample = '';
    try {
      final port = BrainStoreStoryPort(
        store: BrainStore(ref.read(databaseProvider)),
        characterId: cast.characterId,
      );
      final turns = await port.recentTurns(limit: 3);
      if (turns.isNotEmpty) sample = turns.first.text;
    } catch (_) {
      sample = '';
    }
    if (mounted) setState(() => _brainSample = sample);
  }

  String _cardNameOf(String characterId) {
    for (final CharacterSummary summary in _cards) {
      if (summary.card.id == characterId) return summary.name;
    }
    return characterId;
  }

  void _toast(String message) {
    if (mounted) showTopToast(context, message);
  }

  // --- 剧情 ---------------------------------------------------------------

  Future<void> _createStory() async {
    final TextEditingController title = TextEditingController();
    final TextEditingController scene = TextEditingController();
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('新建剧情'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(
                  controller: title,
                  autofocus: true,
                  decoration: const InputDecoration(labelText: '标题'),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: scene,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(labelText: '场景 / 设定（可后改）'),
                ),
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    final String titleText = title.text.trim();
    final String sceneText = scene.text.trim();
    title.dispose();
    scene.dispose();
    if (ok != true) return;
    final StoryStore? store = _store;
    if (store == null || titleText.isEmpty) return;
    final StoryDoc? story = await store.createStory(
      title: titleText,
      scene: sceneText,
    );
    if (!mounted) return;
    if (story == null) {
      _toast('创建失败：检查文游模式与存储权限');
      return;
    }
    await _reload();
  }

  Future<void> _editScene(StoryDoc story) async {
    final TextEditingController scene = TextEditingController(
      text: story.scene,
    );
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('编辑场景'),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: scene,
            autofocus: true,
            minLines: 3,
            maxLines: 6,
            decoration: const InputDecoration(labelText: '场景 / 设定'),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    final String text = scene.text.trim();
    scene.dispose();
    if (ok != true) return;
    await _store?.updateStory(id: story.id, scene: text);
    await _reload();
  }

  Future<void> _deleteStory(StoryDoc story) async {
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这个剧情？'),
        content: Text(
          '只删除文游自己的剧情与演员卡绑定（「${story.title}」）；'
          '信念/词表按角色卡保留，大脑里的记忆完全不动。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(
              '删除',
              style: TextStyle(color: Theme.of(dialogContext).colorScheme.error),
            ),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _store?.deleteStory(story.id);
    await _reload();
  }

  Future<void> _selectStory(String? id) async {
    if (id == null) return;
    await _store?.selectStory(id);
    await _reload();
  }

  // --- 演员卡 -------------------------------------------------------------

  Future<void> _bindCast(StoryDoc story) async {
    final String? characterId = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => SimpleDialog(
        title: const Text('选择演员卡（普通角色卡 = 隔离域）'),
        children: <Widget>[
          for (final CharacterSummary summary in _cards)
            SimpleDialogOption(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(summary.card.id),
              child: ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(summary.title),
                subtitle: Text('characterId: ${summary.card.id}'),
              ),
            ),
          if (_cards.isEmpty) const Text('没有可用角色卡'),
        ],
      ),
    );
    if (characterId == null) return;
    await _store?.bindCast(storyId: story.id, characterId: characterId);
    await _reload();
  }

  Future<void> _unbindCast(StoryDoc story) async {
    await _store?.unbindCast(story.id);
    await _reload();
  }

  // --- 信念 ---------------------------------------------------------------

  Future<void> _addBelief() async {
    final _BeliefFormResult? form = await _showBeliefForm(
      title: '新增信念',
      initial: null,
    );
    if (form == null || !mounted) return;
    final StoryDoc? story = _snap.currentStory;
    if (story == null) return;
    final WenyouBelief? belief = await _store?.addBelief(
      storyId: story.id,
      statement: form.statement,
      anchor: form.anchor,
      confidence: form.confidence,
      topic: form.topic,
      narrative: form.narrative,
    );
    if (!mounted) return;
    if (belief == null) {
      _toast('信念被拒绝：需 statement/anchor 非空、confidence 0..1，且已绑定演员卡');
      return;
    }
    await _reload();
  }

  Future<void> _reviseBelief(WenyouBelief old) async {
    final _BeliefFormResult? form = await _showBeliefForm(
      title: '修正信念（旧行保留，插新行并标记 superseded_by）',
      initial: old,
    );
    if (form == null || !mounted) return;
    final WenyouBelief? next = await _store?.reviseBelief(
      oldId: old.id,
      statement: form.statement,
      anchor: form.anchor,
      confidence: form.confidence,
      topic: form.topic,
    );
    if (!mounted) return;
    if (next == null) {
      _toast('修正失败：新信念不合法');
      return;
    }
    await _reload();
  }

  Future<_BeliefFormResult?> _showBeliefForm({
    required String title,
    WenyouBelief? initial,
  }) async {
    final TextEditingController statement = TextEditingController(
      text: initial?.statement ?? '',
    );
    final TextEditingController anchor = TextEditingController(
      text: initial?.anchor ?? '',
    );
    final TextEditingController topic = TextEditingController(
      text: initial?.topic ?? '',
    );
    final TextEditingController confidence = TextEditingController(
      text: initial == null
          ? '0.7'
          : initial.confidence.toStringAsFixed(2),
    );
    bool narrative = initial?.narrative ?? true;
    final _BeliefFormResult? result = await showDialog<_BeliefFormResult>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) =>
            AlertDialog(
              title: Text(title),
              content: SizedBox(
                width: 440,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      TextField(
                        controller: statement,
                        autofocus: true,
                        minLines: 2,
                        maxLines: 4,
                        decoration: const InputDecoration(
                          labelText: '信念（她以为……）',
                        ),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: anchor,
                        decoration: const InputDecoration(
                          labelText: 'anchor（必须挂物，如「山坡上的石头」）',
                        ),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: topic,
                        decoration: const InputDecoration(labelText: '话题（可空）'),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: confidence,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: const InputDecoration(
                          labelText: '确信度 confidence（0..1，角色自己的确信）',
                        ),
                      ),
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('叙事态信念（work 态不注入）'),
                        value: narrative,
                        onChanged: (bool? value) => setDialogState(
                          () => narrative = value ?? false,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () {
                    final double? value = double.tryParse(
                      confidence.text.trim(),
                    );
                    final String text = statement.text.trim();
                    final String anchorText = anchor.text.trim();
                    if (value == null || text.isEmpty || anchorText.isEmpty) {
                      return;
                    }
                    Navigator.of(dialogContext).pop(
                      _BeliefFormResult(
                        statement: text,
                        anchor: anchorText,
                        topic: topic.text.trim(),
                        confidence: value,
                        narrative: narrative,
                      ),
                    );
                  },
                  child: const Text('保存'),
                ),
              ],
            ),
      ),
    );
    statement.dispose();
    anchor.dispose();
    topic.dispose();
    confidence.dispose();
    return result;
  }

  // --- 词汇 ---------------------------------------------------------------

  Future<void> _addVocabulary() async {
    final TextEditingController term = TextEditingController();
    final TextEditingController definition = TextEditingController();
    String origin = 'user_said';
    bool approved = true;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) =>
            AlertDialog(
              title: const Text('新增词汇'),
              content: SizedBox(
                width: 420,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      TextField(
                        controller: term,
                        autofocus: true,
                        decoration: const InputDecoration(
                          labelText: '术语（2–24 个字，只收关键概念）',
                        ),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: definition,
                        decoration: const InputDecoration(labelText: '她的解释（可空）'),
                      ),
                      const SizedBox(height: 8),
                      DropdownButtonFormField<String>(
                        initialValue: origin,
                        decoration: const InputDecoration(labelText: '来源'),
                        items: <DropdownMenuItem<String>>[
                          for (final String value in WenyouVocabulary.origins)
                            DropdownMenuItem<String>(
                              value: value,
                              child: Text(WenyouVocabulary.originName(value)),
                            ),
                        ],
                        onChanged: (String? value) => setDialogState(
                          () => origin = value ?? 'user_said',
                        ),
                      ),
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('立即批准（模型提议的词须批准后才注入）'),
                        value: approved,
                        onChanged: (bool? value) =>
                            setDialogState(() => approved = value ?? false),
                      ),
                    ],
                  ),
                ),
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: const Text('保存'),
                ),
              ],
            ),
      ),
    );
    final String termText = term.text;
    final String definitionText = definition.text;
    term.dispose();
    definition.dispose();
    if (ok != true || !mounted) return;
    final StoryDoc? story = _snap.currentStory;
    if (story == null) return;
    final WenyouVocabulary? entry = await _store?.addVocabulary(
      storyId: story.id,
      term: termText,
      definition: definitionText,
      origin: origin,
      approved: approved,
    );
    if (!mounted) return;
    if (entry == null) {
      _toast('词不合法（2–24 字、不能换行、不能重复）或未绑定演员卡');
      return;
    }
    await _reload();
  }

  Future<void> _approveVocabulary(String term) async {
    final StoryDoc? story = _snap.currentStory;
    if (story == null) return;
    await _store?.approveVocabulary(storyId: story.id, term: term);
    await _reload();
  }

  // --- 待批准候选（模型抽取）----------------------------------------------

  Future<void> _approvePending(StoryPendingCandidate candidate) async {
    final bool ok = await (_store?.approvePending(candidate.id) ?? false);
    if (!mounted) return;
    if (!ok) {
      _toast('批准失败（候选不合法或演员卡已变更）');
      return;
    }
    _toast(candidate.isBelief ? '已批准为信念' : '已批准为词');
    await _reload();
  }

  Future<void> _rejectPending(StoryPendingCandidate candidate) async {
    await _store?.rejectPending(candidate.id);
    await _reload();
  }

  // --- 声音检查 -----------------------------------------------------------

  Future<void> _runVoiceCheck() async {
    final StoryCastBinding? cast = _snap.castOf(_snap.currentStory?.id);
    if (cast == null) return;
    final String draft = _draft.text.trim();
    if (draft.isEmpty) {
      _toast('先写一句草稿');
      return;
    }
    if (mounted) setState(() => _checking = true);
    final List<String> approved = <String>[
      for (final WenyouVocabulary entry
          in _snap.approvedVocabularyOf(cast.characterId))
        entry.term,
    ];
    final List<String> publicTerms = _keyTerms.text
        .split(RegExp(r'[，,、\s]+'))
        .map((String value) => value.trim())
        .where((String value) => value.isNotEmpty)
        .toList(growable: false);
    final List<String> outOfVocab = validateVoice(
      draft,
      approved,
      keyTerms: publicTerms,
    );
    final double overlap = selfQuoteOverlap(draft, _previousDrafts, 5);
    final double metaphor = metaphorPreserved(
      _brainSample.isEmpty ? null : _brainSample,
      draft,
      approved,
    );
    final WenyouScenario scenario = WenyouScenario(
      id: 'draft',
      title: '草稿',
      vocabulary: approved,
      publicTerms: publicTerms,
      recentAssistantMessages: List<Object?>.of(_previousDrafts),
      beliefs: const <WenyouScenarioBelief>[],
    );
    final WenyouVerdict verdict = judgeVoiceLine(draft, scenario);
    _previousDrafts.insert(0, draft);
    if (_previousDrafts.length > 5) _previousDrafts.removeLast();
    if (!mounted) return;
    setState(() {
      _check = _DraftCheck(
        outOfVocab: outOfVocab,
        selfQuote: overlap,
        metaphor: metaphor,
        verdict: verdict,
      );
      _checking = false;
    });
    // 观测只统计不拦截（写的是文游自己的 wy_events，不写 brain）。
    final StoryStore? store = _store;
    if (outOfVocab.isNotEmpty) {
      await store?.appendEvent(
        kind: 'voice-out-of-vocab',
        payload: <String, Object?>{
          'terms': outOfVocab,
          'queryChars': draft.length,
        },
      );
    }
    if (overlap >= 0.6) {
      await store?.appendEvent(
        kind: 'voice-self-quote',
        payload: <String, Object?>{'overlap': overlap},
      );
    }
  }
}

/// 新增/修正信念表单的返回值。
class _BeliefFormResult {
  const _BeliefFormResult({
    required this.statement,
    required this.anchor,
    required this.topic,
    required this.confidence,
    required this.narrative,
  });

  final String statement;
  final String anchor;
  final String topic;
  final double confidence;
  final bool narrative;
}

/// 声音检查结果的 4 类观测展示。
class _DraftCheckView extends StatelessWidget {
  const _DraftCheckView({required this.check, required this.theme});

  final _DraftCheck check;
  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('① 词表外术语', style: theme.textTheme.bodyMedium),
          Text(
            check.outOfVocab.isEmpty
                ? '无（草稿里的关键术语都在 V 里）'
                : check.outOfVocab.join(' / '),
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 4),
          Text('② 自引重叠', style: theme.textTheme.bodyMedium),
          Text(
            '${(check.selfQuote * 100).round()}%（与本次会话此前草稿的最大 n-gram 重叠，阈值 60%）',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 4),
          Text('③ 比喻保留', style: theme.textTheme.bodyMedium),
          Text(
            '${(check.metaphor * 100).round()}%（只读 brain 原文 -> 草稿保留的私人比喻词比例）',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 4),
          Text('④ 小齿判定', style: theme.textTheme.bodyMedium),
          Text(
            '${wenyouLabelName(check.verdict.label)} · ${check.verdict.reason}',
            style: theme.textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}

/// 关闭时的说明（文游页只会从设置页入口进入，正常不会看到）。
class _DisabledHint extends StatelessWidget {
  const _DisabledHint({required this.theme});

  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.theater_comedy_outlined,
              size: 48,
              color: theme.colorScheme.outline,
            ),
            const SizedBox(height: 12),
            const Text('文游模式当前关闭', style: TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text(
              '关闭时零副作用：不建文件、不读大脑。请回设置页打开「文游模式」。',
              style: theme.textTheme.bodySmall,
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

/// 分组卡片：标题 + 内容（设置页视觉一致：圆角卡片 + 内边距）。
class _Section extends StatelessWidget {
  const _Section({required this.title, required this.child, this.trailing});

  final String title;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  ?trailing,
                ],
              ),
              const SizedBox(height: 6),
              child,
            ],
          ),
        ),
      ),
    );
  }
}

/// 小齿评测结果弹窗（设置页与文游页共用）。
Future<void> showWenyouTeethDialog(
  BuildContext context,
  WenyouFixtureReport report,
) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext dialogContext) {
      final ThemeData theme = Theme.of(dialogContext);
      return AlertDialog(
        title: const Text('小齿评测结果'),
        content: SizedBox(
          width: 460,
          height: 320,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '通过 ${report.passRateText} · 判定一致 '
                '${report.matched}/${report.candidates} · '
                '阈值：每情境 ≥ ${report.thresholds.minAlivePerScenario} 条 alive、'
                '自引重叠 ≥ ${report.thresholds.selfQuoteOverlap}',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              Expanded(
                child: ListView(
                  children: <Widget>[
                    for (final WenyouScenarioReport row in report.rows)
                      _TeethScenarioRow(row: row),
                  ],
                ),
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      );
    },
  );
}

class _TeethScenarioRow extends StatelessWidget {
  const _TeethScenarioRow({required this.row});

  final WenyouScenarioReport row;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool passed = row.mismatches == 0 && row.aliveCount >= 2;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                passed ? Icons.check_circle_outline : Icons.cancel_outlined,
                size: 16,
                color: passed
                    ? theme.colorScheme.primary
                    : theme.colorScheme.error,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${row.title}（${row.id}）',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                'alive ${row.aliveCount} · 不一致 ${row.mismatches}',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
          for (final WenyouScenarioJudgement item in row.judgements)
            Padding(
              padding: const EdgeInsets.only(left: 22, top: 2),
              child: Text(
                '${item.matched ? '✓' : '✗'} 期望 ${item.candidate.expect} · '
                '判定 ${item.verdict.label} · ${item.verdict.reason}',
                style: theme.textTheme.bodySmall,
              ),
            ),
        ],
      ),
    );
  }
}
