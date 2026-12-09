import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/features/sessions/search_snippet.dart';

String _content(List<Map<String, Object?>> blocks) => jsonEncode(blocks);

void main() {
  test('可见正文不含思考过程（搜「混淆」不命中内心独白）', () {
    final content = _content(<Map<String, Object?>>[
      <String, Object?>{'type': 'thinking', 'thinking': '不要和上一个病人混淆'},
      <String, Object?>{'type': 'text', 'text': '今天天气不错，出去走走。'},
    ]);
    expect(visibleSearchText(content), '今天天气不错，出去走走。');
    expect(contentMatchesQuery(content, '混淆'), isFalse);
    expect(contentMatchesQuery(content, '天气'), isTrue);
  });

  test('代码块与正文都算可见内容', () {
    final content = _content(<Map<String, Object?>>[
      <String, Object?>{'type': 'text', 'text': '看这段代码'},
      <String, Object?>{'type': 'code', 'text': 'print("hi")'},
    ]);
    expect(contentMatchesQuery(content, 'print'), isTrue);
  });

  test('片段围绕命中词截取，两端补省略号', () {
    final text = '${'前' * 100}混淆${'后' * 100}';
    final snippet = snippetAroundMatch(text, '混淆', radius: 10);
    expect(snippet.contains('混淆'), isTrue);
    expect(snippet.startsWith('…'), isTrue);
    expect(snippet.endsWith('…'), isTrue);
    expect(snippet.length, lessThan(40));
  });

  test('命中在开头/结尾时不补多余的省略号', () {
    final head = snippetAroundMatch('混淆就是分不清', '混淆', radius: 6);
    expect(head.startsWith('…'), isFalse);
    final tail = snippetAroundMatch('这里说的是混淆', '混淆', radius: 6);
    expect(tail.endsWith('…'), isFalse);
  });

  test('正文里找不到命中词时退回开头一段', () {
    final snippet = snippetAroundMatch('一二三四五六七八九十', '不存在', radius: 3);
    expect(snippet.endsWith('…'), isTrue);
    expect(snippet.startsWith('一二三'), isTrue);
  });
}
