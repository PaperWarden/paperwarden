package dev.paperwarden.paperwarden

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.util.concurrent.Executors

/**
 * The settings database's location and the settings backup file (#64).
 *
 * - `databaseDir`: app-private storage excluded from backups
 *   (`noBackupFilesDir`, ADR-0006).
 * - `save`: the Storage Access Framework's "create document", then the
 *   bytes the core exported are written to the document the user chose.
 * - `open`: "open document", then at most `maxBytes` are read and handed to
 *   the core, which checks them. Nothing here reads the content.
 *
 * No permission is needed for either.
 */
class BackupFiles(private val activity: Activity) {
    private class Pending(val request: Int, val result: MethodChannel.Result, val bytes: ByteArray?, val maxBytes: Long)

    private var pending: Pending? = null
    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "databaseDir" -> result.success(activity.noBackupFilesDir.absolutePath)
            "save" -> save(call, result)
            "open" -> open(call, result)
            else -> result.notImplemented()
        }
    }

    private fun save(call: MethodCall, result: MethodChannel.Result) {
        if (pending != null) return result.error("busy", "a file dialog is already open", null)
        val bytes = call.argument<ByteArray>("bytes") ?: return result.error("invalid", "no bytes", null)
        val name = call.argument<String>("name") ?: "PaperWarden settings.json"
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType("application/json")
            .putExtra(Intent.EXTRA_TITLE, name)
        start(Pending(SAVE, result, bytes, 0), intent)
    }

    private fun open(call: MethodCall, result: MethodChannel.Result) {
        if (pending != null) return result.error("busy", "a file dialog is already open", null)
        val maxBytes = (call.argument<Any>("maxBytes") as? Number)?.toLong()
        if (maxBytes == null || maxBytes <= 0) return result.error("invalid", "no limit", null)
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            // Any type: a renamed or re-typed file is still offered, and the
            // core decides what it is.
            .setType("*/*")
        start(Pending(OPEN, result, null, maxBytes), intent)
    }

    private fun start(request: Pending, intent: Intent) {
        pending = request
        try {
            activity.startActivityForResult(intent, request.request)
        } catch (error: ActivityNotFoundException) {
            pending = null
            request.result.error("unavailable", "no file picker", null)
        }
    }

    /** From [MainActivity.onActivityResult]; true if the result was ours. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != SAVE && requestCode != OPEN) return false
        val request = pending ?: return true
        pending = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            request.result.success(if (requestCode == SAVE) "cancelled" else mapOf("result" to "cancelled"))
            return true
        }
        io.execute {
            val answer: Any = if (requestCode == SAVE) write(uri, request.bytes ?: ByteArray(0)) else read(uri, request.maxBytes)
            main.post { request.result.success(answer) }
        }
        return true
    }

    /** The activity is going away: an open dialog counts as cancelled. */
    fun close() {
        pending?.let { it.result.success(if (it.request == SAVE) "cancelled" else mapOf("result" to "cancelled")) }
        pending = null
        io.shutdown()
    }

    private fun write(uri: Uri, bytes: ByteArray): String = try {
        // "wt": truncate, so a shorter file never keeps an old tail.
        activity.contentResolver.openOutputStream(uri, "wt")?.use { it.write(bytes) }
            ?.let { "saved" } ?: "failed"
    } catch (error: IOException) {
        "failed"
    } catch (error: SecurityException) {
        "failed"
    }

    private fun read(uri: Uri, maxBytes: Long): Map<String, Any> = try {
        activity.contentResolver.openInputStream(uri)?.use { input ->
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(64 * 1024)
            var total = 0L
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                total += count
                if (total > maxBytes) return@use mapOf("result" to "tooLarge")
                out.write(buffer, 0, count)
            }
            mapOf("result" to "picked", "bytes" to out.toByteArray())
        } ?: mapOf("result" to "unreadable")
    } catch (error: IOException) {
        mapOf("result" to "unreadable")
    } catch (error: SecurityException) {
        mapOf("result" to "unreadable")
    }

    companion object {
        private const val SAVE = 0x5058
        private const val OPEN = 0x5059
    }
}
