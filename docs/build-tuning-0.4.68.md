# v0.4.68 构建提速（待构建验证）

0.4.67 的 CI 实测（标准 `ubuntu-24.04`，4 vCPU / 16 GB）：

- arm64 job 267s，arm job 287s；其中 APK 构建 194s / 204s；
- 每次构建都会 `Downloading android-ndk-r28c-linux` + 解压（约 16s），
  再 `Install CMake 3.22.1`（约 3s）；
- 项目没有 `externalNativeBuild` / CMake，`ndkVersion` 只是声明，不需要 NDK。

本版改动：

1. `android/app/build.gradle.kts` 删除 `ndkVersion = flutter.ndkVersion`，
   避免每次下载 NDK/CMake；若后续插件需要 NDK，再显式指定。
2. 构建 job 里把 `android/gradle.properties` 的 `org.gradle.workers.max`
   从 6 改成 4（标准 runner 只有 4 vCPU，6 是本地 10C 机器的配置）。

预期：每个 ABI job 省 20s 左右；实际以 0.4.68 构建日志为准。
如果 NDK 仍被 Flutter/插件拉起，则退回「缓存 NDK + CMake」方案。
