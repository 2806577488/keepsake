import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/voice/tts_client.dart';

/// v0.4.66：DeepSeek TTS 是 `POST /v1/tools/tts` + `{text,voice_id,format}`，
/// 不是 OpenAI 的 `/audio/speech` + `{input,speed,response_format}`。
void main() {
  test('DeepSeek TTS 端点', () {
    expect(
      ttsUrlOf('https://api.deepseek.com'),
      'https://api.deepseek.com/v1/tools/tts',
    );
    expect(
      ttsUrlOf('https://api.deepseek.com/v1'),
      'https://api.deepseek.com/v1/tools/tts',
    );
    expect(
      ttsUrlOf('https://api.openai.com/v1'),
      'https://api.openai.com/v1/audio/speech',
    );
  });

  test('DeepSeek 请求体只含官方字段，音色/格式收敛', () {
    final body = deepSeekTtsBodyOf('你好', voice: 'default', format: 'mp3');
    expect(body['text'], '你好');
    expect(body['voice_id'], deepSeekTtsDefaultVoice);
    expect(body['format'], 'wav');
    expect(body['filter_markdown'], true);
    expect(body.containsKey('input'), isFalse);
    expect(body.containsKey('speed'), isFalse);
    expect(body.containsKey('response_format'), isFalse);
  });

  test('官方音色原样保留', () {
    expect(deepSeekTtsBodyOf('x', voice: 'tide')['voice_id'], 'tide');
  });
}
