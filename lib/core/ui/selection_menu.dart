/// Keepsake（留声）— 自定义文本选择菜单（v0.4.42 / v0.4.53）。
///
/// 原生选择菜单会混进别的 App 注册的「文本处理」项（问AI / 去七猫看看…），
/// 而且标签是英文（Copy / Share / Select all）。这里换成 App 自己画的菜单：
/// - 只读文本（消息气泡）：复制 / 分享 / 全选；
/// - 可编辑输入框：剪切 / 复制 / 粘贴 / 全选 —— v0.4.53 之前漏掉了「粘贴」，
///   输入框长按只能复制和全选，用户没法粘贴。
library;

import 'package:flutter/material.dart';
import 'package:keepsake/core/share/share_service.dart';
import 'package:keepsake/core/ui/share_sheet.dart';

/// 给 `TextField` / `SelectableText` 的 `contextMenuBuilder` 用。
Widget keepsakeContextMenu(
  BuildContext context,
  EditableTextState editableTextState,
) {
  final value = editableTextState.textEditingValue;
  final selection = value.selection;
  final hasSelection = !selection.isCollapsed && selection.isValid;
  // SelectableText 内部是 readOnly 的 EditableText：只读时不出现剪切/粘贴。
  final bool editable = !editableTextState.widget.readOnly;
  final items = <ContextMenuButtonItem>[
    if (editable && hasSelection)
      ContextMenuButtonItem(
        label: '剪切',
        onPressed: () {
          editableTextState.cutSelection(SelectionChangedCause.toolbar);
          ContextMenuController.removeAny();
        },
      ),
    if (hasSelection)
      ContextMenuButtonItem(
        label: '复制',
        onPressed: () {
          editableTextState.copySelection(SelectionChangedCause.toolbar);
          ContextMenuController.removeAny();
        },
      ),
    if (editable)
      ContextMenuButtonItem(
        label: '粘贴',
        onPressed: () {
          editableTextState.pasteText(SelectionChangedCause.toolbar);
          ContextMenuController.removeAny();
        },
      ),
    if (hasSelection)
      ContextMenuButtonItem(
        label: '分享',
        onPressed: () {
          final text = selection.textInside(value.text);
          // 工具栏移除后这个 context 会失效，先拿 Navigator 的稳定 context。
          final shareContext = Navigator.of(context).context;
          ContextMenuController.removeAny();
          final trimmed = text.trim();
          if (trimmed.isNotEmpty) {
            showShareSheet(shareContext, payload: SharePayload(text: trimmed));
          }
        },
      ),
    ContextMenuButtonItem(
      label: '全选',
      onPressed: () {
        editableTextState.selectAll(SelectionChangedCause.toolbar);
        ContextMenuController.removeAny();
      },
    ),
  ];
  return AdaptiveTextSelectionToolbar.buttonItems(
    anchors: editableTextState.contextMenuAnchors,
    buttonItems: items,
  );
}
