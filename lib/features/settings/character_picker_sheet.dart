/// Keepsake（留声）— 角色卡选择弹层（v0.4.64）。
///
/// 背景：「大脑分层」原来把**所有**角色卡渲染成一排 `ChoiceChip`。导入 3000+ 会话后
/// 就是 3000+ 个 chip，打开页面直接卡死，也没法找。
///
/// 规则（与 keepsake-design `docs/brain-layers.md` 同步）：
/// - 页面只显示**当前角色**一行，点击打开本弹层；
/// - 弹层用 `ListView.builder` 虚拟化，只构建可见行；
/// - 顶部搜索按名字过滤（内存过滤，3000 张量级足够快）；
/// - 不预加载会话数/实体，避免为了列表再打一轮重查询。
library;

import 'package:flutter/material.dart';

import 'package:keepsake/core/db/database.dart';

/// 打开角色卡选择弹层；返回选中的卡（取消返回 null）。
Future<CharacterRow?> showCharacterPicker(
  BuildContext context, {
  required List<CharacterRow> cards,
  String? selectedId,
}) {
  return showModalBottomSheet<CharacterRow>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (BuildContext sheetContext) => FractionallySizedBox(
      heightFactor: 0.85,
      child: CharacterPickerSheet(cards: cards, selectedId: selectedId),
    ),
  );
}

/// 可搜索、虚拟化的角色卡列表（独立出来便于单测）。
class CharacterPickerSheet extends StatefulWidget {
  const CharacterPickerSheet({super.key, required this.cards, this.selectedId});

  final List<CharacterRow> cards;
  final String? selectedId;

  @override
  State<CharacterPickerSheet> createState() => _CharacterPickerSheetState();
}

class _CharacterPickerSheetState extends State<CharacterPickerSheet> {
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<CharacterRow> get _filtered {
    final String query = _query.trim().toLowerCase();
    if (query.isEmpty) return widget.cards;
    return <CharacterRow>[
      for (final CharacterRow card in widget.cards)
        if (displayNameOf(card).toLowerCase().contains(query)) card,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final List<CharacterRow> rows = _filtered;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '切换角色（${widget.cards.length}）',
                  style: theme.textTheme.titleMedium,
                ),
              ),
              Text('显示 ${rows.length}', style: theme.textTheme.bodySmall),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: TextField(
            controller: _search,
            autofocus: false,
            textInputAction: TextInputAction.search,
            onChanged: (String value) => setState(() => _query = value),
            decoration: InputDecoration(
              hintText: '搜索角色名',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      tooltip: '清除',
                      icon: const Icon(Icons.close),
                      onPressed: () {
                        _search.clear();
                        setState(() => _query = '');
                      },
                    ),
            ),
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: rows.isEmpty
              ? Center(
                  child: Text('没有匹配的角色卡', style: theme.textTheme.bodyMedium),
                )
              : ListView.builder(
                  itemCount: rows.length,
                  itemBuilder: (BuildContext context, int index) {
                    final CharacterRow card = rows[index];
                    final bool selected = card.id == widget.selectedId;
                    return ListTile(
                      dense: true,
                      leading: CircleAvatar(
                        child: Text(
                          card.emoji.trim().isEmpty ? '🤖' : card.emoji,
                          style: const TextStyle(fontSize: 16),
                        ),
                      ),
                      title: Text(
                        displayNameOf(card),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        '${card.source.isEmpty ? '角色卡' : card.source} · ${card.id}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: selected
                          ? Icon(Icons.check, color: theme.colorScheme.primary)
                          : null,
                      onTap: () => Navigator.of(context).pop(card),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

/// 展示名：空名回落「未命名角色」。
String displayNameOf(CharacterRow card) {
  final String name = card.name.trim();
  return name.isEmpty ? '未命名角色' : name;
}
