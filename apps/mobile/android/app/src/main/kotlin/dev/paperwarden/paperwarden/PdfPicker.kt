package dev.paperwarden.paperwarden

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.Executors

/**
 * Shows the Storage Access Framework picker and copies the picked file into
 * app-private storage (#89).
 *
 * The Rust core prepares the destination, an empty file in a fresh workspace
 * under [pickedDir], and checks the copy afterwards. This only moves bytes:
 * it reads the picked file once, through the read-only grant the picker
 * gives, stops past `maxBytes`, and never writes the original or looks at
 * the content. No permission is needed. Only [KeptFiles] keeps a grant, for
 * a document the user's library remembers (ADR-0009); `openKept` copies such
 * a document again, the same way.
 *
 * `pickPdfs` does the same for several files at once: one prepared
 * destination each, and never more files than destinations.
 *
 * A photo from the camera (#117) takes the same path: the system camera app
 * writes it to [CaptureProvider]'s file, and it is copied from there into
 * the prepared destination under the same limit, then deleted.
 */
class PdfPicker(private val activity: Activity, private val kept: KeptFiles) {
    private class Pending(
        val destination: File,
        val maxBytes: Long,
        val result: MethodChannel.Result,
        /** For `pickPdfs`: every destination, else null. */
        val several: List<File>? = null,
    )

    private var pending: Pending? = null
    private val copies = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    /** App-private, excluded from backups, and used for nothing else. */
    private val pickedDir: File get() = File(activity.noBackupFilesDir, "picked")

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pickedDir" -> result.success(pickedDir.absolutePath)
            "pickPdf" -> pick(call, result)
            "pickPdfs" -> pickSeveral(call, result)
            "capturePhoto" -> capture(call, result)
            "openKept" -> openKept(call, result)
            else -> result.notImplemented()
        }
    }

    private fun pick(call: MethodCall, result: MethodChannel.Result) {
        if (pending != null) return result.error("busy", "the picker is already open", null)
        val destination = call.argument<String>("destination")?.let(::File)
        val maxBytes = (call.argument<Any>("maxBytes") as? Number)?.toLong()
        if (destination == null || maxBytes == null || maxBytes <= 0 || !isPrepared(destination)) {
            return result.error("invalid", "not a prepared destination", null)
        }
        val intent = openIntent(call)
            ?: return result.error("invalid", "not a type PaperWarden opens", null)
        pending = Pending(destination, maxBytes, result)
        try {
            activity.startActivityForResult(intent, REQUEST)
        } catch (error: ActivityNotFoundException) {
            pending = null
            result.error("unavailable", "no document picker", null)
        }
    }

    /** The picker for the asked types, or null if PaperWarden does not open one. */
    private fun openIntent(call: MethodCall): Intent? {
        // Hints for the picker only; the core checks what the file is.
        val types = call.argument<List<String>>("mimeTypes") ?: listOf("application/pdf")
        if (types.isEmpty() || !PICKABLE.containsAll(types)) return null
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType(types.singleOrNull() ?: "*/*")
        if (types.size > 1) intent.putExtra(Intent.EXTRA_MIME_TYPES, types.toTypedArray())
        return intent
    }

    private fun pickSeveral(call: MethodCall, result: MethodChannel.Result) {
        if (pending != null) return result.error("busy", "the picker is already open", null)
        val destinations = call.argument<List<String>>("destinations")?.map(::File)
        val maxBytes = (call.argument<Any>("maxBytes") as? Number)?.toLong()
        if (destinations.isNullOrEmpty() || destinations.distinct().size != destinations.size ||
            maxBytes == null || maxBytes <= 0 || !destinations.all(::isPrepared)
        ) {
            return result.error("invalid", "not prepared destinations", null)
        }
        val intent = openIntent(call)
            ?: return result.error("invalid", "not a type PaperWarden opens", null)
        intent.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        pending = Pending(destinations.first(), maxBytes, result, destinations)
        try {
            activity.startActivityForResult(intent, REQUEST)
        } catch (error: ActivityNotFoundException) {
            pending = null
            result.error("unavailable", "no document picker", null)
        }
    }

    private fun openKept(call: MethodCall, result: MethodChannel.Result) {
        val uri = call.argument<String>("address")?.let(Uri::parse)
        val destination = call.argument<String>("destination")?.let(::File)
        val maxBytes = (call.argument<Any>("maxBytes") as? Number)?.toLong()
        if (uri == null || destination == null || maxBytes == null || maxBytes <= 0 || !isPrepared(destination)) {
            return result.error("invalid", "not a prepared destination", null)
        }
        // Only what the user picked and the library kept, never any other address.
        if (!kept.isKept(uri)) return result.success(mapOf("result" to UNREADABLE))
        copies.execute {
            // Already kept, so it is not "the last picked" that is kept next.
            val answer = copy(uri, Pending(destination, maxBytes, result), remember = false)
            main.post { result.success(answer) }
        }
    }

    private fun capture(call: MethodCall, result: MethodChannel.Result) {
        if (pending != null) return result.error("busy", "the picker is already open", null)
        val destination = call.argument<String>("destination")?.let(::File)
        val maxBytes = (call.argument<Any>("maxBytes") as? Number)?.toLong()
        if (destination == null || maxBytes == null || maxBytes <= 0 || !isPrepared(destination)) {
            return result.error("invalid", "not a prepared destination", null)
        }
        val photo = CaptureProvider.file(activity)
        photo.parentFile?.mkdirs()
        photo.delete()
        // The camera app may write the photo, and only the photo; the grant
        // ends with the capture.
        val intent = Intent(MediaStore.ACTION_IMAGE_CAPTURE)
            .putExtra(MediaStore.EXTRA_OUTPUT, CaptureProvider.uri(activity))
            .addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION)
        pending = Pending(destination, maxBytes, result)
        try {
            activity.startActivityForResult(intent, CAPTURE)
        } catch (error: ActivityNotFoundException) {
            pending = null
            result.error("unavailable", "no camera app", null)
        }
    }

    /** The destination is an existing, empty file inside [pickedDir]. */
    private fun isPrepared(destination: File): Boolean {
        val root = pickedDir.canonicalFile
        val file = destination.canonicalFile
        return file.path.startsWith(root.path + File.separator) && file.isFile && file.length() == 0L
    }

    /** From [MainActivity.onActivityResult]; true if the result was the picker's. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == CAPTURE) return onCaptured(resultCode)
        if (requestCode != REQUEST) return false
        val request = pending ?: return true
        pending = null
        if (request.several != null && resultCode == Activity.RESULT_OK && data != null) {
            onSeveral(request, request.several, data)
            return true
        }
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            request.result.success(mapOf("result" to "cancelled"))
            return true
        }
        copies.execute {
            val answer = copy(uri, request)
            main.post { request.result.success(answer) }
        }
        return true
    }

    /** One file comes as the intent's data, several as its clip. */
    private fun onSeveral(request: Pending, destinations: List<File>, data: Intent) {
        val clip = data.clipData
        val uris = if (clip != null) (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri } else listOfNotNull(data.data)
        copies.execute {
            val files = uris.zip(destinations).map { (uri, destination) ->
                copy(uri, Pending(destination, request.maxBytes, request.result))
            }
            val left = (uris.size - destinations.size).coerceAtLeast(0)
            main.post { request.result.success(mapOf("result" to "picked", "files" to files, "left" to left)) }
        }
    }

    private fun onCaptured(resultCode: Int): Boolean {
        val request = pending ?: return true
        pending = null
        val photo = CaptureProvider.file(activity)
        if (resultCode != Activity.RESULT_OK) {
            photo.delete()
            request.result.success(mapOf("result" to "cancelled"))
            return true
        }
        copies.execute {
            val outcome = try {
                if (photo.length() == 0L) {
                    UNREADABLE
                } else {
                    FileInputStream(photo).use { input ->
                        FileOutputStream(request.destination).use { output ->
                            copyBounded(input, output, request.maxBytes)
                        }
                    }
                }
            } catch (error: IOException) {
                UNREADABLE
            } finally {
                photo.delete()
            }
            main.post { request.result.success(mapOf("result" to outcome)) }
        }
        return true
    }

    /** The activity is going away: an open picker counts as cancelled. */
    fun close() {
        pending?.result?.success(mapOf("result" to "cancelled"))
        pending = null
        copies.shutdown()
    }

    private fun copy(uri: Uri, request: Pending, remember: Boolean = true): Map<String, Any?> {
        val outcome = try {
            activity.contentResolver.openInputStream(uri)?.use { input ->
                FileOutputStream(request.destination).use { output ->
                    copyBounded(input, output, request.maxBytes)
                }
            } ?: UNREADABLE
        } catch (error: IOException) {
            UNREADABLE
        } catch (error: SecurityException) {
            UNREADABLE
        }
        if (remember && outcome == "picked") kept.last = uri
        return mapOf("result" to outcome, "name" to kept.displayName(uri))
    }

    companion object {
        /** PDFs, and images for OCR (#116). */
        // Any file: only the security check, which identifies it itself.
        private const val ANY = "*/*"
        private val PICKABLE = setOf("application/pdf", "image/png", "image/jpeg", ANY)
        // Activity request codes are app-wide, and MainActivity offers each
        // result to the picker first: keep them distinct from BackupFiles'
        // 0x5058, 0x5059 and 0x505B, or the picker swallows their results.
        private const val REQUEST = 0x5057
        private const val CAPTURE = 0x505A
        private const val UNREADABLE = "unreadable"

        /**
         * Copies at most [maxBytes] and answers `picked`, or stops at the
         * first byte past it and answers `tooLarge`.
         */
        fun copyBounded(input: InputStream, output: FileOutputStream, maxBytes: Long): String {
            val buffer = ByteArray(64 * 1024)
            var total = 0L
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                total += read
                if (total > maxBytes) return "tooLarge"
                output.write(buffer, 0, read)
            }
            output.fd.sync()
            return "picked"
        }
    }
}
