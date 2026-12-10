import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/characters/character_service.dart';
import 'package:keepsake/core/db/database.dart';

/// v0.4.66：导入模式 `per`（每个会话一张卡）必须真的每个会话一张，
/// 不能全落到同一张默认卡（之前的行为）。
void main() {
  late AppDatabase db;
  late CharacterService service;

  setUp(() {
    db = AppDatabase.memory();
    service = CharacterService(db);
  });

  tearDown(() async {
    await db.close();
  });

  test('每个会话一张卡，且同名去重', () async {
    final String a = await db.createSession(title: '张三');
    final String b = await db.createSession(title: '李四');
    final String c = await db.createSession(title: '张三');

    final int created = await service.assignPerSessionCards(<String>[a, b, c]);
    expect(created, 3);

    final snapshot = await service.list();
    expect(snapshot.length, 3);
    final Set<String> names = <String>{for (final item in snapshot) item.name};
    expect(names.contains('张三'), isTrue);
    expect(names.contains('李四'), isTrue);
    // 同名第二张自动加序号。
    expect(names.any((name) => name.startsWith('张三 ') || name == '张三 2'), true);

    final sessions = await db.allSessions();
    final Set<String?> bound = <String?>{
      for (final session in sessions) session.characterId,
    };
    expect(bound.length, 3, reason: '三个会话应绑三张不同的卡');
    expect(await service.unboundSessionIds(), isEmpty);
  });

  test('已绑到可用卡的会话跳过', () async {
    final String a = await db.createSession(title: '甲');
    final CharacterRow card = await db.createCharacter(name: '已有卡');
    await db.setSessionCharacter(a, card.id);

    final int created = await service.assignPerSessionCards(<String>[a]);
    expect(created, 0);
  });
}
