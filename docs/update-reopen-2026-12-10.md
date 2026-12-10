# 覆盖安装后回不到 App：通知兜底（v0.4.65）

> 2026-12-10。用户反馈：应用内更新装完后，停留在系统安装器（常见是华为应用市场）。

## 原因

- 安装走 `Intent.ACTION_VIEW` 拉起系统安装器；装完系统发 `MY_PACKAGE_REPLACED`；
- `UpdateRestartReceiver` 收到后 `startActivity(MainActivity)`；
- Android 10+（尤其华为/荣耀）会拦截**后台启动 Activity**，异常被 catch 后静默；
- 结果：安装器关闭，回到系统安装器/应用市场，用户以为「没更新/没回到 App」。

## 修正

`MY_PACKAGE_REPLACED` 里先尝试直接拉回前台；失败时发一条通知：

- 渠道 `keepsake_update`（「应用更新」，IMPORTANCE_DEFAULT，仅首次创建）；
- 标题「Keepsake 已更新」，正文「点此回到 App」；
- `PendingIntent.getActivity` → `MainActivity`，带 `keepsake.update.reopen`；
- 通知权限被关 / 厂商限制时静默（更新本身已成功）。

## 注意

- 华为应用市场里搜不到 Keepsake；如果是从应用市场安装的，装的是别的 App。
- Keepsake 的更新只走「设置 → 检查更新」（下载 GitHub Release 的 APK）；
- 应用市场安装器的返回行为不受 App 控制，只能靠上面的通知兜底。

## 测试

原生改动，无 Dart 单测；由 CI 构建 APK，真机验证：检查更新 → 安装 →
若停留安装器，通知栏出现「Keepsake 已更新 · 点此回到 App」。
