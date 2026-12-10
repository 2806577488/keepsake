# 语音转文字（ASR）：端点修正（v0.4.61）

> 2026-12-10。用户反馈「按住说话」转不出字。查下来不是录音/权限问题，
> 是 **DeepSeek 的 ASR 端点与参数写错**。

## 现象

- 录音正常（WAV 16k 单声道 16bit，<=60s，<8MiB，格式本身符合 DeepSeek 要求）；
- 请求发到 `https://api.deepseek.com/audio/transcriptions`（OpenAI Whisper 习惯）；
- DeepSeek 官方 ASR 是 `POST https://api.deepseek.com/v1/tools/asr`；
- 404/405 被 [asr_client.dart] 映射成 `asrUnsupported`，
  UI 显示「语音识别接口不存在：当前平台可能不支持 ASR（目前只有 DeepSeek 提供）」，
  看起来像平台不支持，实际是 URL 错了。

## 修正

1. `asrUrlOf()`：
   - `api.deepseek.com` → `{base}/v1/tools/asr`（base 已带 `/v1` 时不重复）；
   - 其它 OpenAI 兼容平台 → 保持 `{base}/audio/transcriptions`。
2. 请求体：DeepSeek 只发 multipart 的 `file` 字段；
   `model` / `language` 只在 Whisper 兼容平台发送（DeepSeek 文档没有这两个参数）。
3. 响应仍取 `text`（DeepSeek 返回 `{request_id,text,duration_ms}`，兼容）。

## 限制对照（DeepSeek 文档）

| 项 | 要求 | App 现状 |
|---|---|---|
| 格式 | 16 位 PCM WAV / Ogg Opus | WAV（`AudioEncoder.wav`）✅ |
| 采样率 | 8k/16k/22.05k/…/48k | 16k ✅ |
| 声道 | 单/双（双声道只认左） | 单声道 ✅ |
| 大小 | <= 8 MiB | 60s 约 1.9 MiB ✅ |
| 时长 | <= 120s | 60s 上限 ✅ |

## 已知同类问题（本次未改）

TTS（朗读）也是 OpenAI 风格推断：App 用 `{base}/audio/speech` +
`{input,voice_id,speed,response_format}`；DeepSeek 实际是
`POST /v1/tools/tts` + JSON `{text,voice_id,format}`（音色 stella/tide，格式 wav/pcm，
不支持语速）。需要单独一批改，见后续版本。

## 测试

`test/voice_asr_test.dart`：
- DeepSeek 端点（含 base 带 `/v1`、带尾斜杠）；
- 其它平台仍走 Whisper 路径；
- DeepSeek 请求只带 `file`，不带 model/language；
- 404 仍映射为「平台不支持 ASR」。
