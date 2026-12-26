package dev.paperwarden.paperwarden

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors

/**
 * The settings database's location and the settings backup file (#64).
 *
 * - `databaseDir`: app-private storage excluded from backups
 *   (`noBackupFilesDir`, ADR-0006).
 * - `save`: the Storage Access Framework's "create document", then the
 *   bytes the core exported are written to the document the user chose.
 *   Instead of bytes, `path` names a finished file in this app's caches
 *   (a merged PDF, #111), which is copied without loading it whole.
 *   `mimeType` is one of [SAVE_TYPES].
 * - `saveAll` (Convert, #126): the Storage Access Framework's "open
 *   document tree", then each of `files` (a finished file in this app's
 *   caches, a `name` and a `mimeType`) is copied into a new document in the
 *   folder the user chose. The provider renames a name already taken.
 * - `open`: "open document", then at most `maxBytes` are read and handed to
 *   the core, which checks them. Nothing here reads the content.
 *
 * No permission is needed for either.
 */
class BackupFiles(private val activity: Activity, private val kept: KeptFiles) {
    private class Pending(
        val request: Int,
        val result: MethodChannel.Result,
        val bytes: ByteArray?,
        val maxBytes: Long,
        val source: File? = null,
        val files: List<Saved> = emptyList(),
    )

    /** One file for `saveAll`. */
    private class Saved(val source: File, val name: String, val type: String)

    private var pending: Pending? = null
    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "databaseDir" -> result.success(activity.noBackupFilesDir.absolutePath)
            "save" -> save(call, result)
            "open" -> open(call, result)
            "saveAll" -> saveAll(call, result)
            else -> result.notImplemented()
        }
    }

    private fun save(call: MethodCall, result: MethodChannel.Result) {
        if (pending != null) return result.error("busy", "a file dialog is already open", null)
        val bytes = call.argument<ByteArray>("bytes")
        val source = call.argument<String>("path")?.let(::cachedFile)
        if ((bytes == null) == (source == null)) return result.error("invalid", "no bytes or file", null)
        val type = call.argument<String>("mimeType") ?: "application/json"
        if (type !in SAVE_TYPES) return result.error("invalid", "unsupported type", null)
        val name = call.argument<String>("name") ?: "PaperWarden settings.json"
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType(type)
            .putExtra(Intent.EXTRA_TITLE, name)
        start(Pending(SAVE, result, bytes, 0, source), intent)
    }

    private fun saveAll(call: MethodCall, result: MethodChannel.Result) {
        if (pending != null) return result.error("busy", "a file dialog is already open", null)
        val files = call.argument<List<Map<String, Any?>>>("files")?.map { file ->
            val source = (file["path"] as? String)?.let(::cachedFile)
            val name = file["name"] as? String
            val type = file["mimeType"] as? String
            if (source == null || name.isNullOrBlank() || type !in SAVE_TYPES) {
                return result.error("invalid", "a file to save is not valid", null)
            }
            Saved(source, name, type!!)
        }
        if (files.isNullOrEmpty() || files.size > MAX_SAVE_ALL) return result.error("invalid", "no files", null)
        start(Pending(SAVE_ALL, result, null, 0, files = files), Intent(Intent.ACTION_OPEN_DOCUMENT_TREE))
    }

    /**
     * [path] if it is an existing file inside this app's caches, else null.
     * Dart's `Directory.systemTemp` is `codeCacheDir` on Android.
     */
    private fun cachedFile(path: String): File? {
        val file = File(path).canonicalFile
        val roots = listOf(activity.cacheDir, activity.codeCacheDir).map { it.canonicalPath + File.separator }
        return file.takeIf { it.isFile && roots.any(it.path::startsWith) }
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
        if (requestCode != SAVE && requestCode != OPEN && requestCode != SAVE_ALL) return false
        val request = pending ?: return true
        pending = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            request.result.success(if (requestCode == SAVE) "cancelled" else mapOf("result" to "cancelled"))
            return true
        }
        io.execute {
            val answer: Any = when (requestCode) {
                SAVE -> write(uri, request).also { if (it == "saved") kept.last = uri }
                SAVE_ALL -> writeAll(uri, request.files)
                else -> read(uri, request.maxBytes)
            }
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

    private fun write(uri: Uri, request: Pending): String = try {
        // "wt": truncate, so a shorter file never keeps an old tail.
        activity.contentResolver.openOutputStream(uri, "wt")?.use { output ->
            val source = request.source
            if (source != null) source.inputStream().use { it.copyTo(output) } else output.write(request.bytes ?: ByteArray(0))
        }?.let { "saved" } ?: "failed"
    } catch (error: IOException) {
        "failed"
    } catch (error: SecurityException) {
        "failed"
    }

    /**
     * Copies [files] into new documents in the folder [tree]; stops at the
     * first failure, and deletes the document it could not finish.
     */
    private fun writeAll(tree: Uri, files: List<Saved>): Map<String, Any> {
        var saved = 0
        var unfinished: Uri? = null
        fun failed(): Map<String, Any> {
            unfinished?.let(::delete)
            return mapOf("result" to "failed", "count" to saved)
        }
        try {
            val folder = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
            for (file in files) {
                val document = DocumentsContract.createDocument(activity.contentResolver, folder, file.type, file.name)
                    ?: return failed()
                unfinished = document
                val copied = activity.contentResolver.openOutputStream(document, "wt")?.use { output ->
                    file.source.inputStream().use { it.copyTo(output) }
                }
                if (copied == null) return failed()
                unfinished = null
                saved++
            }
        } catch (error: IOException) {
            return failed()
        } catch (error: SecurityException) {
            return failed()
        } catch (error: IllegalArgumentException) {
            return failed()
        }
        return mapOf("result" to "saved", "count" to saved)
    }

    /** Deletes a document this class made; if the provider can't, it stays. */
    private fun delete(document: Uri) {
        try {
            DocumentsContract.deleteDocument(activity.contentResolver, document)
        } catch (error: IOException) {
            // Already gone.
        } catch (error: RuntimeException) {
            // Not allowed or not supported by this provider.
        }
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
        // Distinct from PdfPicker's 0x5057 and 0x505A: request codes are
        // app-wide.
        private const val SAVE = 0x5058
        private const val OPEN = 0x5059
        private const val SAVE_ALL = 0x505B

        /** The most files one `saveAll` copies: a PDF's pages, bounded. */
        private const val MAX_SAVE_ALL = 5000

        /** What `save` may be asked to create. */
        private val SAVE_TYPES = setOf("application/json", "application/pdf", "text/plain", "image/png", "image/jpeg")
    }
}
