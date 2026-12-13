package dev.paperwarden.paperwarden

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.File
import java.io.FileNotFoundException

/**
 * Lends the camera app one file to write a photo into (#117).
 *
 * The system camera is asked for a photo with `ACTION_IMAGE_CAPTURE`, which
 * needs no camera permission in PaperWarden: the camera app takes the
 * picture and writes it to the URI it is given. This provider serves that
 * URI, a single fixed file in the cache, and nothing else. It is not
 * exported; the camera app reaches it only through the one-time grant on
 * the capture intent. [PdfPicker] copies the photo into a private copy the
 * core prepared, as for a picked file, and deletes this one.
 */
class CaptureProvider : ContentProvider() {
    override fun onCreate(): Boolean = true

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        val context = context ?: throw FileNotFoundException("no context")
        if (uri != uri(context)) throw FileNotFoundException("not the capture file")
        val file = file(context)
        file.parentFile?.mkdirs()
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.parseMode(mode))
    }

    /** Some camera apps ask for the name and size before writing. */
    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? {
        val context = context ?: return null
        if (uri != uri(context)) return null
        val columns = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        return MatrixCursor(columns, 1).apply { addRow(arrayOf<Any>(NAME, file(context).length())) }
    }

    override fun getType(uri: Uri): String = "image/jpeg"

    override fun insert(uri: Uri, values: ContentValues?): Uri? = null

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0

    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?,
    ): Int = 0

    companion object {
        private const val NAME = "photo.jpg"

        /** The one file the camera writes; in the cache, never backed up. */
        fun file(context: Context): File = File(File(context.cacheDir, "capture"), NAME)

        fun uri(context: Context): Uri = Uri.Builder()
            .scheme("content")
            .authority("${context.packageName}.capture")
            .path(NAME)
            .build()
    }
}
