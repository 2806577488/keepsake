import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Mermaid 的样式逻辑在 WebView 桥接 JS 里（没有 JS 运行时可在 flutter test 中执行），
/// 这里锁住关键入口，防止后续改动把 ChatGPT 风格或自定义配色能力改丢。
void main() {
  late String bridge;
  late String block;

  setUpAll(() {
    bridge = File('assets/web/mermaid_bridge.js').readAsStringSync();
    block = File('lib/features/chat/widgets/mermaid_block.dart')
        .readAsStringSync();
  });

  test('桥接脚本：先换行长标签，再用白底圆角新主题渲染并美化结果', () {
    expect(bridge, contains('wrapFlowchartLabels(code)'));
    expect(bridge, contains('beautifyFlowchart(svg)'));
    expect(bridge, contains("theme: 'base'"));
    expect(bridge, contains("primaryColor: '#FFFFFF'"));
    expect(bridge, contains("lineColor: '#9AA1AA'"));
    expect(bridge, contains('htmlLabels: false'));
    expect(bridge, contains('wrappingWidth: 280'));
    expect(bridge, contains("rect.setAttribute('rx'"));
    expect(bridge, contains('darkFill'));
    expect(bridge, contains('font-weight'));
    expect(bridge, contains('stripSimpleHtml'));
  });

  test('桥接脚本：只美化 flowchart，旧绿色主题不再写死', () {
    expect(bridge, contains("role.indexOf('flowchart') < 0"));
    expect(bridge, contains('wrapFlowchartLabels'));
    expect(bridge, isNot(contains("primaryColor: '#E7F0EA'")));
    expect(bridge, isNot(contains("lineColor: '#5A6B61'")));
    expect(bridge, isNot(contains('rankSpacing: 55')));
  });

  test('Flutter 端：圆角卡片、内边距补偿、不再有遮挡的「放大」文字', () {
    expect(block, contains('BorderRadius.circular(18)'));
    expect(block, contains('constraints.deflate('));
    expect(block, contains('Icons.open_in_full'));
    expect(block, isNot(contains("'放大'")));
    expect(block, contains('EdgeInsets.fromLTRB'));
  });
}
