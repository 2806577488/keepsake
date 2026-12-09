package app.keepsake.keepsake

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * 覆盖安装完成后把 App 拉回前台（v0.4.55）。
 *
 * 为什么不用 PackageInstaller 会话：0.4.53 用它安装，部分机型上「点了更新什么都不
 * 弹」——安装会话没把系统安装器拉起来。所以安装仍走最可靠的 ACTION_VIEW；装完
 * 系统会给本包发 `MY_PACKAGE_REPLACED`，这里把它转成一次 MainActivity 启动。
 */
class UpdateRestartReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        val launch = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra("keepsake.update.reopen", true)
        }
        try {
            context.startActivity(launch)
        } catch (_: Exception) {
            // 后台启动被系统拦下时静默失败：更新本身已经装好了。
        }
    }
}
