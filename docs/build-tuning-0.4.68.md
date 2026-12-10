# 构建提速记录（0.4.68 实测）

## 0.4.67 基线

- arm job 287s，arm64 job 267s；APK 构建 204s / 194s；
- 每次构建下载 `android-ndk-r28c` + CMake（约 20s）。

## 0.4.68 尝试

1. 删除 `android/app/build.gradle.kts` 的 `ndkVersion = flutter.ndkVersion`；
2. CI 把 `org.gradle.workers.max` 从 6 改成 4。

实测（run 48573236336）：

- arm job **266s**，arm64 job **209s**；
- APK 构建 **169s / 144s**（比 0.4.67 快 35s / 50s，含缓存波动）；
- 但日志里仍有 **76 行** `android-ndk` 下载/解压 —— Flutter/插件仍会拉起 NDK，
  删除 `ndkVersion` 没有省掉它。

## 结论

- 恢复 `ndkVersion = flutter.ndkVersion`，避免插件版本漂移；
- NDK 改为在构建库缓存 `/usr/local/lib/android/sdk/ndk` 与 `cmake`，
  key `keepsake-android-ndk-r28c-v1`；Flutter 升级换 NDK 版本时同步改 key；
- `workers.max=4` 保留在 CI（标准 runner 4 vCPU）。
