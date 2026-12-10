/// Keepsake（留声）— 弹层里的**多行输入框**（v0.4.62）。
///
/// 背景：`专业规范` / `系统提示词` 原来是 `TextField(minLines: 6, maxLines: 10)`
/// 直接塞在 `AlertDialog` 的 Column 里。键盘弹起后弹层可用高度变小，
/// 输入框仍按 6~10 行长高，结果把内容/文字挤出弹层，看起来像「文字超出输入框」。
///
/// 规则（与 keepsake-design `SPEC.md` §4.6.2 同步）：
/// - 固定可视高度（约 5~6 行，上限 200、下限 120），**内部滚动**，不随内容长高；
/// - 圆角用 `rCard`（多行字段不是胶囊，见 design CHECKLIST G）；
/// - `expands + maxLines: null`，文字永远在框内；
/// - 弹层本身仍然 `scrollable`，键盘再高也不会溢出。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme.dart';

/// 弹层多行输入：固定高度 + 内部滚动。
class DialogMultilineField extends StatelessWidget {
  const DialogMultilineField({
    super.key,
    required this.controller,
    required this.hintText,
    this.autofocus = true,
    this.minHeight = 120,
    this.maxHeight = 200,
  });

  final TextEditingController controller;
  final String hintText;
  final bool autofocus;
  final double minHeight;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final s = KeepsakeSkinColors.of(context);
    // 屏幕越矮，框越矮；仍保证至少 minHeight，弹层外层用 scrollable 兜底。
    final double screen = MediaQuery.sizeOf(context).height;
    final double height = math
        .min(maxHeight, screen * 0.26)
        .clamp(minHeight, maxHeight);
    return SizedBox(
      height: height,
      child: TextField(
        controller: controller,
        autofocus: autofocus,
        expands: true,
        minLines: null,
        maxLines: null,
        keyboardType: TextInputType.multiline,
        textAlignVertical: TextAlignVertical.top,
        decoration: InputDecoration(
          hintText: hintText,
          isDense: true,
          contentPadding: const EdgeInsets.all(12),
          // 多行字段用 rCard，不跟全局 rField（A 皮肤是胶囊）走。
          border: OutlineInputBorder(borderRadius: s.rCard),
          enabledBorder: OutlineInputBorder(
            borderRadius: s.rCard,
            borderSide: BorderSide(color: s.c.ov),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: s.rCard,
            borderSide: BorderSide(color: s.c.selBar, width: 1.2),
          ),
        ),
      ),
    );
  }
}
