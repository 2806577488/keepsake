package app.keepsake.keepsake

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.SystemClock

/**
 * 覆盖安装完成后把 App 拉回前台（v0.4.55）。
 *
 * 为什么不用 PackageInstaller 会话：0.4.53 用它安装，部分机型上「点了更新什么都不
 * 弹」——安装会话没把系统安装器拉起来。所以安装仍走最可靠的 ACTION_VIEW；装完
 * 系统会给本包发 `MY_PACKAGE_REPLACED`，这里把它转成一次 MainActivity 启动。
 *
 * v0.4.65：华为/荣耀等系统会拦截「后台启动 Activity」，`startActivity` 静默失败后
 * 用户会停留在系统安装器（常常是华为应用市场）。这里加一条通知兜底：
 * 「Keepsake 已更新 · 点此回到 App」，点通知一定能回前台。
 */
class UpdateRestartReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        val launch = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra("keepsake.update.reopen", true)
        }
        val opened = try {
            context.startActivity(launch)
            true
        } catch (_: Exception) {
            // 后台启动被系统拦下（Android 10+ / 华为等）：落到下面的通知。
            false
        }
        // v0.4.66：有些厂商不抛异常、只在系统里静默丢弃 startActivity。
        // 用 AlarmManager 的 PendingIntent 再拉一次（系统代发，不受后台启动限制）。
        scheduleRelaunch(context, launch)
        if (!opened) postReopenNotification(context, launch)
    }

    /** 1.5 秒后由系统代发一次「打开 MainActivity」的 PendingIntent。 */
    private fun scheduleRelaunch(context: Context, launch: Intent) {
        try {
            val pending = PendingIntent.getActivity(
                context,
                1002,
                launch,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val alarm = context.getSystemService(AlarmManager::class.java) ?: return
            alarm.set(
                AlarmManager.RTC_WAKEUP,
                SystemClock.elapsedRealtime() + 1500L,
                pending,
            )
        } catch (_: Exception) {
            // 闹钟被限制也不影响更新本身。
        }
    }

    /** 后台启动被拦时的兜底：一条「点此回到 App」的通知。 */
    private fun postReopenNotification(context: Context, launch: Intent) {
        try {
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            val channelId = "keepsake_update"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        channelId,
                        "应用更新",
                        NotificationManager.IMPORTANCE_DEFAULT,
                    ).apply {
                        description = "覆盖安装完成后的「点此打开」提示"
                    },
                )
            }
            val pending = PendingIntent.getActivity(
                context,
                1001,
                launch,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, channelId)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context)
            }
            val notification = builder
                .setSmallIcon(android.R.drawable.stat_sys_download_done)
                .setContentTitle("Keepsake 已更新")
                .setContentText("点此回到 App")
                .setContentIntent(pending)
                .setAutoCancel(true)
                .build()
            manager.notify(1001, notification)
        } catch (_: Exception) {
            // 通知权限被关 / 厂商限制：更新本身已经装好，保持静默。
        }
    }
}
