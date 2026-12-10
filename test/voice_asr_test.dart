import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:keepsake/core/voice/asr_client.dart';
import 'package:keepsake/core/voice/voice_error.dart';
import 'package:keepsake/core/voice/voice_guards.dart';

/// v0.4.61：DeepSeek 的 ASR 是 `POST /v1/tools/asr`（只收 file），
/// 不是 OpenAI 的 `/audio/transcriptions`；这里把端点与字段钉住。
void main() {
  VoiceCapabilities deepSeekCaps() => VoiceCapabilities(
    presetId: 'deepseek',
    name: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com',
    apiKey: 'sk-test',
    supportsAsr: true,
  );

  test('DeepSeek 端点 = /v1/tools/asr', () {
    expect(
      asrUrlOf('https://api.deepseek.com'),
      'https://api.deepseek.com/v1/tools/asr',
    );
    expect(
      asrUrlOf('https://api.deepseek.com/'),
      'https://api.deepseek.com/v1/tools/asr',
    );
    expect(
      asrUrlOf('https://api.deepseek.com/v1'),
      'https://api.deepseek.com/v1/tools/asr',
    );
  });

  test('其它 OpenAI 兼容平台仍走 Whisper 路径', () {
    expect(
      asrUrlOf('https://api.openai.com/v1'),
      'https://api.openai.com/v1/audio/transcriptions',
    );
  });

  test('DeepSeek 请求不带 model/language，只带 file', () async {
    late http.BaseRequest captured;
    final MockClient client = MockClient((http.BaseRequest request) async {
      captured = request;
      return http.Response(
        '{"request_id":"r1","text":"你好","duration_ms":1200}',
        200,
        headers: <String, String>{'content-type': 'application/json'},
      );
    });
    final AsrClient asr = AsrClient(client: client);
    final String text = await asr.transcribe(
      caps: deepSeekCaps(),
      wav: Uint8List.fromList(<int>[0, 0, 1, 0, 2, 0]),
      model: 'whisper-1',
      language: 'zh',
    );
    expect(text, '你好');
    expect(captured.url.toString(), 'https://api.deepseek.com/v1/tools/asr');
    expect(captured, isA<http.Request>());
    final http.Request request = captured as http.Request;
    expect(request.headers['content-type'], contains('multipart/form-data'));
    final String body = latin1.decode(request.bodyBytes);
    expect(body, contains('name="file"'));
    expect(body, isNot(contains('name="model"')));
    expect(body, isNot(contains('name="language"')));
  });

  test('404 仍按「平台不支持 ASR」处理', () async {
    final MockClient client = MockClient(
      (http.BaseRequest request) async => http.Response('not found', 404),
    );
    final AsrClient asr = AsrClient(client: client);
    expect(
      () => asr.transcribe(
        caps: deepSeekCaps(),
        wav: Uint8List.fromList(<int>[0, 1, 2]),
      ),
      throwsA(isA<VoiceError>()),
    );
  });
}
