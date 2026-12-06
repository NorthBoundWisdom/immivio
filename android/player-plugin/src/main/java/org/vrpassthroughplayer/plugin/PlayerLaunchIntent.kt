package org.vrpassthroughplayer.plugin

import android.content.ComponentName
import android.content.Context
import android.content.Intent

/** Resolves the single immersive player entry point across vendors. */
internal object PlayerLaunchIntent {
    const val GODOT_APP_ACTIVITY = "com.godot.game.GodotApp"
    const val GODOT_APP_LAUNCHER_ALIAS = "com.godot.game.GodotAppLauncher"
    const val IMMERSIVE_HMD_CATEGORY = "org.khronos.openxr.intent.category.IMMERSIVE_HMD"

    internal fun componentClassName(godotAppExported: Boolean): String =
        if (godotAppExported) GODOT_APP_ACTIVITY else GODOT_APP_LAUNCHER_ALIAS

    internal fun forContext(context: Context): Intent {
        val godotAppExported = runCatching {
            context.packageManager
                .getActivityInfo(ComponentName(context.packageName, GODOT_APP_ACTIVITY), 0)
                .exported
        }
            .getOrDefault(false)
        return Intent(Intent.ACTION_MAIN)
            .setClassName(context.packageName, componentClassName(godotAppExported))
            .addCategory(IMMERSIVE_HMD_CATEGORY)
            .addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP
            )
    }
}
