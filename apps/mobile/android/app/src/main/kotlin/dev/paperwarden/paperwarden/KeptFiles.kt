package dev.paperwarden.paperwarden

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Read access to the documents the user's library remembers (ADR-0009).
 *
 * The system's file dialogs lend access to one file until the app stops.
 * [keepLast] asks the system to keep it, for reading only, for the file the
 * user picked or saved last; [forget] gives it back. The user can take it
 * away at any time too, and then the document no longer opens. Which
 * documents are remembered is decided and stored in the Rust store.
 */
class KeptFiles(private val activity: Activity) {
    /** The file the user picked or saved last in this run. */
    @Volatile
    var last: Uri? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "keepLast" -> result.success(keepLast())
            "forget" -> {
                call.argument<List<String>>("addresses")?.forEach { release(Uri.parse(it)) }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    fun isKept(uri: Uri): Boolean =
        activity.contentResolver.persistedUriPermissions.any { it.isReadPermission && it.uri == uri }

    /** The name to show; never used as a path. */
    fun displayName(uri: Uri): String? = try {
        activity.contentResolver
            .query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { cursor -> if (cursor.moveToFirst()) cursor.getString(0) else null }
    } catch (error: RuntimeException) {
        null
    }

    /** The last file's address and name, or null if access to it cannot be kept. */
    private fun keepLast(): Map<String, String?>? {
        val uri = last ?: return null
        last = null
        return try {
            activity.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
            mapOf("address" to uri.toString(), "name" to displayName(uri))
        } catch (error: SecurityException) {
            null // This provider does not offer lasting access.
        }
    }

    private fun release(uri: Uri) {
        try {
            activity.contentResolver.releasePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        } catch (error: SecurityException) {
            // Already taken back.
        }
    }
}
