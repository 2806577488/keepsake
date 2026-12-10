/// Keepsake（留声）— 实体全量列表页（v0.4.66）。
///
/// 「大脑分层」里一张卡可能抽到几百上千个实体（导入后尤其多）。页面只直出最近
/// 20 条，其余进这里：可搜索、`ListView.builder` 虚拟化，不再一次性构建全部行。
library;

import 'package:flutter/material.dart';

import 'package:keepsake/core/brain/brain_entities.dart';
import 'package:keepsake/core/db/database.dart';

class EntityListScreen extends StatefulWidget {
  const EntityListScreen({
    super.key,
    required this.entities,
    required this.onOpen,
  });

  final List<EntityRow> entities;
  final ValueChanged<EntityRow> onOpen;

  @override
  State<EntityListScreen> createState() => _EntityListScreenState();
}

class _EntityListScreenState extends State<EntityListScreen> {
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<EntityRow> get _filtered {
    final String query = _query.trim().toLowerCase();
    if (query.isEmpty) return widget.entities;
    return <EntityRow>[
      for (final EntityRow entity in widget.entities)
        if (entity.name.toLowerCase().contains(query)) entity,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final List<EntityRow> rows = _filtered;
    return Scaffold(
      appBar: AppBar(title: Text('实体（${widget.entities.length}）')),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              controller: _search,
              textInputAction: TextInputAction.search,
              onChanged: (String value) => setState(() => _query = value),
              decoration: InputDecoration(
                hintText: '搜索名字',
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
          Expanded(
            child: rows.isEmpty
                ? Center(
                    child: Text('没有匹配的实体', style: theme.textTheme.bodyMedium),
                  )
                : ListView.builder(
                    itemCount: rows.length,
                    itemBuilder: (BuildContext context, int index) {
                      final EntityRow entity = rows[index];
                      return ListTile(
                        leading: Icon(_iconOf(entity.kind)),
                        title: Text(entity.name),
                        subtitle: Text(kindLabelOf(entity.kind)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => widget.onOpen(entity),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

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
