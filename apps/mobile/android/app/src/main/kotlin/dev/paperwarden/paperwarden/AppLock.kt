package dev.paperwarden.paperwarden

import android.app.Activity
import android.content.pm.PackageManager
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.view.WindowManager
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * App Lock's two platform parts: the system's fingerprint or face prompt,
 * and keeping the app's content out of screenshots and the recents view.
 *
 * The PIN and every decision about it live in the Rust store. The prompt is
 * the system's own; the app learns only whether it succeeded.
 */
class AppLock(private val activity: Activity) {
    private var asking: CancellationSignal? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "biometricAvailable" -> result.success(available())
            "authenticate" -> authenticate(result)
            "setSecure" -> {
                val secure = call.argument<Boolean>("secure")
                    ?: return result.error("invalid", "missing argument", null)
                if (secure) {
                    activity.window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                } else {
                    activity.window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    fun close() {
        asking?.cancel()
        asking = null
    }

    /** Whether the device has a fingerprint or face enrolled that apps may ask for. */
    private fun available(): Boolean = when {
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.R ->
            activity.getSystemService(BiometricManager::class.java)
                ?.canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_WEAK) ==
                BiometricManager.BIOMETRIC_SUCCESS
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ->
            @Suppress("DEPRECATION")
            activity.getSystemService(BiometricManager::class.java)?.canAuthenticate() ==
                BiometricManager.BIOMETRIC_SUCCESS
        // Android 9 has the prompt but cannot say whether anything is
        // enrolled; the prompt itself then fails, and the PIN remains.
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.P ->
            activity.packageManager.hasSystemFeature(PackageManager.FEATURE_FINGERPRINT)
        else -> false
    }

    private fun authenticate(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P || asking != null) return result.success(false)
        val signal = CancellationSignal()
        asking = signal
        var answered = false
        fun answer(success: Boolean) {
            if (answered) return
            answered = true
            asking = null
            result.success(success)
        }
        BiometricPrompt.Builder(activity)
            .setTitle("Unlock PaperWarden")
            .setNegativeButton("Use PIN", activity.mainExecutor) { _, _ -> answer(false) }
            .build()
            .authenticate(
                signal,
                activity.mainExecutor,
                object : BiometricPrompt.AuthenticationCallback() {
                    override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult?) = answer(true)

                    // One finger not recognized is not the end: the prompt stays.
                    override fun onAuthenticationError(code: Int, message: CharSequence?) = answer(false)
                },
            )
    }
}
