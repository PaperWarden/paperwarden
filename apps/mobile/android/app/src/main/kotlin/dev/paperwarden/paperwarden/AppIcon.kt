package dev.paperwarden.paperwarden

import android.app.Activity
import android.content.ComponentName
import android.content.pm.PackageManager
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Shows the app icon of the chosen uniform, by enabling its launcher entry in
 * the manifest and disabling the others.
 *
 * Android closes an app whose launcher entry goes away under it, so the icon
 * only changes once the app has left the screen.
 */
class AppIcon(private val activity: Activity) {
    private var wanted: String? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "set") return result.notImplemented()
        val uniform = call.arguments as? String
        if (uniform !in UNIFORMS) return result.error("invalid", "unknown uniform", null)
        wanted = uniform
        result.success(null)
    }

    /** Makes the change, now that the app is not on the screen. */
    fun apply() {
        val chosen = wanted ?: return
        wanted = null
        // First the new one, so that there is never none.
        for (uniform in UNIFORMS.sortedByDescending { it == chosen }) {
            val entry = ComponentName(activity, "$PACKAGE.${uniform.replaceFirstChar(Char::uppercase)}Icon")
            val state =
                if (uniform == chosen) {
                    PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                } else {
                    PackageManager.COMPONENT_ENABLED_STATE_DISABLED
                }
            val packages = activity.packageManager
            val now = packages.getComponentEnabledSetting(entry)
            val same = now == state ||
                now == PackageManager.COMPONENT_ENABLED_STATE_DEFAULT && (uniform == DEFAULT) == (uniform == chosen)
            if (!same) packages.setComponentEnabledSetting(entry, state, PackageManager.DONT_KILL_APP)
        }
    }

    private companion object {
        const val PACKAGE = "dev.paperwarden.paperwarden"
        const val DEFAULT = "navy"
        val UNIFORMS = listOf("navy", "khaki", "forest", "burgundy", "charcoal", "copper")
    }
}
