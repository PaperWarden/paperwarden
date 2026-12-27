package dev.paperwarden.paperwarden

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.DeadObjectException
import android.os.IBinder
import android.os.Parcel
import android.os.ParcelFileDescriptor
import android.os.Process
import android.os.SystemClock
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicReference

/**
 * Runs one render, transform or recognition in a fresh [RenderService]
 * process and waits for it (#59, #80, #116).
 *
 * The app process never loads PDFium or runs qpdf or Tesseract. For each job this binds the isolated
 * service, passes the staged input and the job's output as file descriptors,
 * and waits at most the job's time limit plus [GRACE_MS]. Then it unbinds,
 * which makes Android discard the process, and waits for the process to die,
 * so the next job always starts in a new one. A render that overruns is
 * killed that way; a process that crashes or hits its memory ceiling only
 * ends the job.
 *
 * Paths are those the Rust job runner chose inside the job's workspace;
 * nothing here reads or writes the document.
 */
class RenderClient(private val context: Context) {
    data class Request(
        val input: String,
        val output: String,
        val page: Int,
        val maxWidth: Int,
        val maxHeight: Int,
        val maxInputBytes: Long,
        val maxOutputBytes: Long,
        val timeLimitMs: Long,
        val memoryBudgetBytes: Long,
    )

    /** A qpdf transform; [transform] is the encoded transform (passwords included). */
    class TransformRequest(
        val input: String,
        val output: String,
        val transform: ByteArray,
        val maxInputBytes: Long,
        val maxOutputBytes: Long,
        val timeLimitMs: Long,
        val memoryBudgetBytes: Long,
    )

    /** A qpdf merge of [inputs], in order (#84). */
    class MergeRequest(
        val inputs: List<String>,
        val output: String,
        val transform: ByteArray,
        val maxInputBytes: Long,
        val maxOutputBytes: Long,
        val timeLimitMs: Long,
        val memoryBudgetBytes: Long,
    )

    /**
     * A job on the image at [input]: Tesseract recognising its text (#116),
     * or a one-page PDF of it (#117), corrected or kept as it is ([mode],
     * scans only; see `ScanMode::from_code`, #121).
     */
    class ImageRequest(
        val input: String,
        val output: String,
        val maxInputBytes: Long,
        val maxOutputBytes: Long,
        val timeLimitMs: Long,
        val memoryBudgetBytes: Long,
        val mode: Int = 0,
    )

    fun ocr(request: ImageRequest): Map<String, Any> {
        val model = model() ?: return ended("unavailable")
        return call(request.timeLimitMs) { binder -> transactOcr(binder, request, model) }
    }

    fun scan(request: ImageRequest): Map<String, Any> =
        call(request.timeLimitMs) { binder -> transactScan(binder, request) }

    fun merge(request: MergeRequest): Map<String, Any> =
        try {
            call(request.timeLimitMs) { binder -> transactMerge(binder, request) }
        } finally {
            request.transform.fill(0)
        }

    fun render(request: Request): Map<String, Any> =
        call(request.timeLimitMs) { binder -> transactRender(binder, request) }

    fun transform(request: TransformRequest): Map<String, Any> =
        withSpec(request, RenderProtocol.TRANSFORM)

    /** Searches a PDF's text; the request's transform is the encoded query. */
    fun find(request: TransformRequest): Map<String, Any> =
        withSpec(request, RenderProtocol.FIND)

    private fun withSpec(request: TransformRequest, code: Int): Map<String, Any> =
        try {
            call(request.timeLimitMs) { binder -> transactWithSpec(binder, request, code) }
        } finally {
            request.transform.fill(0)
        }

    private fun call(timeLimitMs: Long, transact: (IBinder) -> Map<String, Any>): Map<String, Any> {
        val connected = CountDownLatch(1)
        val service = AtomicReference<IBinder?>()
        val connection = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName, binder: IBinder) {
                service.set(binder)
                connected.countDown()
            }

            override fun onServiceDisconnected(name: ComponentName) {}
        }
        val started = SystemClock.elapsedRealtime()
        val intent = Intent(context, RenderService::class.java)
        if (!context.bindService(intent, connection, Context.BIND_AUTO_CREATE)) {
            context.unbindService(connection)
            return ended("unavailable")
        }
        val died = CountDownLatch(1)
        try {
            if (!connected.await(START_TIMEOUT_MS, TimeUnit.MILLISECONDS)) return ended("unavailable")
            val binder = service.get() ?: return ended("unavailable")
            binder.linkToDeath({ died.countDown() }, 0)
            val call = Executors.newSingleThreadExecutor()
            try {
                val answer = call.submit<Map<String, Any>> { transact(binder) }
                val wait = timeLimitMs + GRACE_MS
                return try {
                    answer.get(wait, TimeUnit.MILLISECONDS)
                } catch (_: TimeoutException) {
                    ended("timedOut")
                } catch (error: ExecutionException) {
                    // The process died mid-call: the watchdog at the time
                    // limit, the engine crashing, or the memory ceiling.
                    val elapsed = SystemClock.elapsedRealtime() - started
                    if (error.cause is DeadObjectException && elapsed >= timeLimitMs) {
                        ended("timedOut")
                    } else {
                        ended("died")
                    }
                }
            } finally {
                call.shutdownNow()
            }
        } finally {
            context.unbindService(connection)
            // An isolated service with no bindings left is killed; wait so the
            // next job never reuses this process.
            if (service.get() != null) died.await(DEATH_TIMEOUT_MS, TimeUnit.MILLISECONDS)
        }
    }

    private fun transactRender(binder: IBinder, request: Request): Map<String, Any> {
        val input = ParcelFileDescriptor.open(File(request.input), ParcelFileDescriptor.MODE_READ_ONLY)
        val output = ParcelFileDescriptor.open(
            File(request.output),
            ParcelFileDescriptor.MODE_WRITE_ONLY or ParcelFileDescriptor.MODE_TRUNCATE,
        )
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(RenderProtocol.DESCRIPTOR)
            data.writeFileDescriptor(input.fileDescriptor)
            data.writeFileDescriptor(output.fileDescriptor)
            data.writeInt(request.page)
            data.writeInt(request.maxWidth)
            data.writeInt(request.maxHeight)
            data.writeLong(request.maxInputBytes)
            data.writeLong(request.maxOutputBytes)
            data.writeLong(request.timeLimitMs)
            data.writeLong(request.memoryBudgetBytes)
            // Our copies close below; the service holds its own duplicates.
            binder.transact(RenderProtocol.RENDER, data, reply, 0)
            return answer(reply)
        } finally {
            data.recycle()
            reply.recycle()
            input.close()
            output.close()
        }
    }

    private fun transactWithSpec(
        binder: IBinder,
        request: TransformRequest,
        code: Int,
    ): Map<String, Any> {
        val input = ParcelFileDescriptor.open(File(request.input), ParcelFileDescriptor.MODE_READ_ONLY)
        val output = ParcelFileDescriptor.open(
            File(request.output),
            ParcelFileDescriptor.MODE_WRITE_ONLY or ParcelFileDescriptor.MODE_TRUNCATE,
        )
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(RenderProtocol.DESCRIPTOR)
            data.writeFileDescriptor(input.fileDescriptor)
            data.writeFileDescriptor(output.fileDescriptor)
            data.writeByteArray(request.transform)
            data.writeLong(request.maxInputBytes)
            data.writeLong(request.maxOutputBytes)
            data.writeLong(request.timeLimitMs)
            data.writeLong(request.memoryBudgetBytes)
            binder.transact(code, data, reply, 0)
            return answer(reply)
        } finally {
            data.recycle()
            reply.recycle()
            input.close()
            output.close()
        }
    }

    /**
     * The OCR model, copied out of the APK's assets into no-backup storage
     * the first time (the service needs a plain file to read from the start),
     * and again whenever its size no longer matches the asset's. Null if the
     * APK carries no model.
     */
    @Synchronized
    private fun model(): File? {
        val file = File(context.noBackupFilesDir, "tessdata/$MODEL")
        return try {
            val expected = context.assets.openFd("tessdata/$MODEL").use { it.length }
            if (file.length() != expected) {
                file.parentFile?.mkdirs()
                val partial = File(file.parentFile, "$MODEL.partial")
                context.assets.open("tessdata/$MODEL").use { from ->
                    partial.outputStream().use { to -> from.copyTo(to) }
                }
                if (!partial.renameTo(file)) return null
            }
            file
        } catch (_: java.io.IOException) {
            null
        }
    }

    private fun transactScan(binder: IBinder, request: ImageRequest): Map<String, Any> {
        val input = ParcelFileDescriptor.open(File(request.input), ParcelFileDescriptor.MODE_READ_ONLY)
        val output = ParcelFileDescriptor.open(
            File(request.output),
            ParcelFileDescriptor.MODE_WRITE_ONLY or ParcelFileDescriptor.MODE_TRUNCATE,
        )
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(RenderProtocol.DESCRIPTOR)
            data.writeFileDescriptor(input.fileDescriptor)
            data.writeFileDescriptor(output.fileDescriptor)
            data.writeLong(request.maxInputBytes)
            data.writeLong(request.maxOutputBytes)
            data.writeLong(request.timeLimitMs)
            data.writeLong(request.memoryBudgetBytes)
            data.writeInt(request.mode)
            binder.transact(RenderProtocol.SCAN, data, reply, 0)
            return answer(reply)
        } finally {
            data.recycle()
            reply.recycle()
            input.close()
            output.close()
        }
    }

    private fun transactOcr(binder: IBinder, request: ImageRequest, model: File): Map<String, Any> {
        val input = ParcelFileDescriptor.open(File(request.input), ParcelFileDescriptor.MODE_READ_ONLY)
        val modelFd = ParcelFileDescriptor.open(model, ParcelFileDescriptor.MODE_READ_ONLY)
        val output = ParcelFileDescriptor.open(
            File(request.output),
            ParcelFileDescriptor.MODE_WRITE_ONLY or ParcelFileDescriptor.MODE_TRUNCATE,
        )
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(RenderProtocol.DESCRIPTOR)
            data.writeFileDescriptor(input.fileDescriptor)
            data.writeFileDescriptor(modelFd.fileDescriptor)
            data.writeFileDescriptor(output.fileDescriptor)
            data.writeLong(request.maxInputBytes)
            data.writeLong(request.maxOutputBytes)
            data.writeLong(request.timeLimitMs)
            data.writeLong(request.memoryBudgetBytes)
            binder.transact(RenderProtocol.OCR, data, reply, 0)
            return answer(reply)
        } finally {
            data.recycle()
            reply.recycle()
            input.close()
            modelFd.close()
            output.close()
        }
    }

    private fun transactMerge(binder: IBinder, request: MergeRequest): Map<String, Any> {
        val inputs = request.inputs.map {
            ParcelFileDescriptor.open(File(it), ParcelFileDescriptor.MODE_READ_ONLY)
        }
        val output = ParcelFileDescriptor.open(
            File(request.output),
            ParcelFileDescriptor.MODE_WRITE_ONLY or ParcelFileDescriptor.MODE_TRUNCATE,
        )
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(RenderProtocol.DESCRIPTOR)
            data.writeInt(inputs.size)
            inputs.forEach { data.writeFileDescriptor(it.fileDescriptor) }
            data.writeFileDescriptor(output.fileDescriptor)
            data.writeByteArray(request.transform)
            data.writeLong(request.maxInputBytes)
            data.writeLong(request.maxOutputBytes)
            data.writeLong(request.timeLimitMs)
            data.writeLong(request.memoryBudgetBytes)
            binder.transact(RenderProtocol.MERGE, data, reply, 0)
            return answer(reply)
        } finally {
            data.recycle()
            reply.recycle()
            inputs.forEach { it.close() }
            output.close()
        }
    }

    private fun answer(reply: Parcel): Map<String, Any> = mapOf(
        "end" to "finished",
        "status" to reply.readInt(),
        "pid" to reply.readInt(),
        "uid" to reply.readInt(),
        "isolated" to (reply.readInt() == 1),
        "internetGranted" to (reply.readInt() == 1),
        "apkMappings" to (reply.createStringArrayList() ?: arrayListOf<String>()),
        "appPid" to Process.myPid(),
        "appUid" to Process.myUid(),
    )

    private fun ended(end: String): Map<String, Any> = mapOf(
        "end" to end,
        "status" to -1,
        "appPid" to Process.myPid(),
        "appUid" to Process.myUid(),
    )

    companion object {
        const val GRACE_MS = 2_000L
        const val START_TIMEOUT_MS = 10_000L
        const val DEATH_TIMEOUT_MS = 2_000L

        /** Tesseract's English "fast" model (scripts/fetch_tesseract.py). */
        const val MODEL = "eng.traineddata"
    }
}
