package dev.paperwarden.paperwarden

import android.Manifest
import android.app.Service
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Binder
import android.os.Build
import android.os.IBinder
import android.os.Parcel
import android.os.ParcelFileDescriptor
import android.os.Process
import java.io.File

/**
 * Hosts PDFium, qpdf, Tesseract and scan correction in their own disposable
 * process (#59, #80, #116, #117; ADR-0007, ADR-0008).
 *
 * Declared with `android:isolatedProcess`: the process runs under a fresh
 * user id with no permissions, no network and no access to the app's files.
 * It receives the staged input and the job's output as file descriptors and
 * hands them to Rust (`paperwarden_pdf::service::serve` to render,
 * `paperwarden_pdf::find::serve` to search its text,
 * `paperwarden_qpdf::service::serve` to transform,
 * `paperwarden_ocr::service::serve` to recognise text,
 * `paperwarden_scan::service::serve` to correct a photographed page), which
 * confines the
 * process (time limit, memory ceiling) before any engine runs. This class
 * is transport only; it never reads the document.
 *
 * One process serves one job: [RenderClient] unbinds after each job, and
 * Android then discards the process.
 */
class RenderService : Service() {
    private val binder = object : Binder() {
        override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
            if (code != RenderProtocol.RENDER && code != RenderProtocol.TRANSFORM &&
                code != RenderProtocol.MERGE && code != RenderProtocol.OCR &&
                code != RenderProtocol.SCAN && code != RenderProtocol.FIND
            ) {
                return super.onTransact(code, data, reply, flags)
            }
            data.enforceInterface(RenderProtocol.DESCRIPTOR)
            // Only PaperWarden itself may ask; the service is not exported.
            if (Binder.getCallingUid() != applicationInfo.uid) {
                throw SecurityException("render requests come from PaperWarden only")
            }
            val status = when (code) {
                RenderProtocol.RENDER -> render(data)
                RenderProtocol.TRANSFORM -> withSpec(data, RenderNative::transform)
                RenderProtocol.FIND -> withSpec(data, RenderNative::find)
                RenderProtocol.OCR -> ocr(data)
                RenderProtocol.SCAN -> scan(data)
                else -> merge(data)
            }
            reply?.writeInt(status)
            reply?.writeInt(Process.myPid())
            reply?.writeInt(Process.myUid())
            reply?.writeInt(if (isIsolated()) 1 else 0)
            reply?.writeInt(if (internetGranted()) 1 else 0)
            reply?.writeStringList(apkMappings())
            return true
        }
    }

    private fun render(data: Parcel): Int {
        val input = data.readFileDescriptor()
        val output = data.readFileDescriptor()
        val page = data.readInt()
        val maxWidth = data.readInt()
        val maxHeight = data.readInt()
        val maxInputBytes = data.readLong()
        val maxOutputBytes = data.readLong()
        val timeLimitMs = data.readLong()
        val memoryBudgetBytes = data.readLong()
        if (input == null || output == null) {
            input?.close()
            output?.close()
            return RenderProtocol.INVALID_REQUEST
        }
        // Ownership of both descriptors passes to Rust, which closes them.
        return RenderNative.render(
            input.detachFd(), output.detachFd(), page, maxWidth, maxHeight,
            maxInputBytes, maxOutputBytes, timeLimitMs, memoryBudgetBytes,
        )
    }

    /**
     * A job with an encoded request besides its input and output: a qpdf
     * transform, or what to search for.
     */
    private fun withSpec(
        data: Parcel,
        native: (Int, Int, Int, Long, Long, Long, Long) -> Int,
    ): Int {
        val input = data.readFileDescriptor()
        val output = data.readFileDescriptor()
        val spec = data.createByteArray()
        val maxInputBytes = data.readLong()
        val maxOutputBytes = data.readLong()
        val timeLimitMs = data.readLong()
        val memoryBudgetBytes = data.readLong()
        if (input == null || output == null || spec == null || spec.size > RenderProtocol.MAX_SPEC_BYTES) {
            input?.close()
            output?.close()
            spec?.fill(0)
            return RenderProtocol.INVALID_REQUEST
        }
        // The encoded transform can hold passwords, so it reaches Rust
        // through a pipe in memory, never a file. It fits the pipe's buffer.
        val (specRead, specWrite) = ParcelFileDescriptor.createPipe()
        try {
            ParcelFileDescriptor.AutoCloseOutputStream(specWrite).use { it.write(spec) }
        } catch (error: java.io.IOException) {
            specRead.close()
            input.close()
            output.close()
            return RenderProtocol.INVALID_REQUEST
        } finally {
            spec.fill(0)
        }
        // Ownership of all three descriptors passes to Rust, which closes them.
        return native(
            input.detachFd(), output.detachFd(), specRead.detachFd(),
            maxInputBytes, maxOutputBytes, timeLimitMs, memoryBudgetBytes,
        )
    }

    private fun ocr(data: Parcel): Int {
        val input = data.readFileDescriptor()
        val model = data.readFileDescriptor()
        val output = data.readFileDescriptor()
        val maxInputBytes = data.readLong()
        val maxOutputBytes = data.readLong()
        val timeLimitMs = data.readLong()
        val memoryBudgetBytes = data.readLong()
        if (input == null || model == null || output == null) {
            input?.close()
            model?.close()
            output?.close()
            return RenderProtocol.INVALID_REQUEST
        }
        // Ownership of all three descriptors passes to Rust, which closes them.
        return RenderNative.ocr(
            input.detachFd(), model.detachFd(), output.detachFd(),
            maxInputBytes, maxOutputBytes, timeLimitMs, memoryBudgetBytes,
        )
    }

    private fun scan(data: Parcel): Int {
        val input = data.readFileDescriptor()
        val output = data.readFileDescriptor()
        val maxInputBytes = data.readLong()
        val maxOutputBytes = data.readLong()
        val timeLimitMs = data.readLong()
        val memoryBudgetBytes = data.readLong()
        // Scan correction or Images to PDF (#121); Rust refuses unknown modes.
        val mode = data.readInt()
        if (input == null || output == null) {
            input?.close()
            output?.close()
            return RenderProtocol.INVALID_REQUEST
        }
        // Ownership of both descriptors passes to Rust, which closes them.
        return RenderNative.scan(
            input.detachFd(), output.detachFd(),
            maxInputBytes, maxOutputBytes, timeLimitMs, memoryBudgetBytes, mode,
        )
    }

    private fun merge(data: Parcel): Int {
        val count = data.readInt()
        if (count < 2 || count > RenderProtocol.MAX_INPUTS) return RenderProtocol.INVALID_REQUEST
        val inputs = List(count) { data.readFileDescriptor() }
        val output = data.readFileDescriptor()
        val spec = data.createByteArray()
        val maxInputBytes = data.readLong()
        val maxOutputBytes = data.readLong()
        val timeLimitMs = data.readLong()
        val memoryBudgetBytes = data.readLong()
        if (inputs.any { it == null } || output == null || spec == null ||
            spec.size > RenderProtocol.MAX_SPEC_BYTES
        ) {
            inputs.forEach { it?.close() }
            output?.close()
            spec?.fill(0)
            return RenderProtocol.INVALID_REQUEST
        }
        // The handoff Rust reads (paperwarden_qpdf::service::split_handoff):
        // the input count, each input's descriptor in order, then the encoded
        // transform, all little-endian, through a pipe in memory.
        val handoff = java.nio.ByteBuffer.allocate(4 + 4 * count + spec.size)
            .order(java.nio.ByteOrder.LITTLE_ENDIAN)
        handoff.putInt(count)
        // Ownership of every input passes to Rust, which closes them.
        inputs.forEach { handoff.putInt(it!!.detachFd()) }
        handoff.put(spec)
        spec.fill(0)
        val bytes = handoff.array()
        val (handoffRead, handoffWrite) = ParcelFileDescriptor.createPipe()
        try {
            ParcelFileDescriptor.AutoCloseOutputStream(handoffWrite).use { it.write(bytes) }
        } catch (error: java.io.IOException) {
            handoffRead.close()
            output.close()
            return RenderProtocol.INVALID_REQUEST
        } finally {
            bytes.fill(0)
        }
        return RenderNative.merge(
            output.detachFd(), handoffRead.detachFd(),
            maxInputBytes, maxOutputBytes, timeLimitMs, memoryBudgetBytes,
        )
    }

    override fun onBind(intent: Intent): IBinder = binder

    private fun isIsolated(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.P && Process.isIsolated()

    // Evidence for the device tests: which parts of the APK this process has
    // mapped. Native libraries load straight from the APK, so a mapping's file
    // offset shows which library it is (PaperWarden's PDFium lives here only).
    private fun apkMappings(): List<String> =
        runCatching {
            File("/proc/self/maps").readLines().filter { it.endsWith(applicationInfo.sourceDir) }
        }.getOrDefault(emptyList())

    // Even a debug build, whose app process may hold INTERNET for Flutter's
    // tooling, gives the isolated process no network permission.
    private fun internetGranted(): Boolean =
        checkSelfPermission(Manifest.permission.INTERNET) == PackageManager.PERMISSION_GRANTED
}

/** The Binder contract between [RenderClient] and [RenderService]. */
internal object RenderProtocol {
    const val DESCRIPTOR = "dev.paperwarden.paperwarden.RenderService"
    const val RENDER = IBinder.FIRST_CALL_TRANSACTION
    const val TRANSFORM = IBinder.FIRST_CALL_TRANSACTION + 1
    const val MERGE = IBinder.FIRST_CALL_TRANSACTION + 2
    const val OCR = IBinder.FIRST_CALL_TRANSACTION + 3
    const val SCAN = IBinder.FIRST_CALL_TRANSACTION + 4
    const val FIND = IBinder.FIRST_CALL_TRANSACTION + 5

    /** `paperwarden_core::runner::MAX_INPUTS`. */
    const val MAX_INPUTS = 32

    /** `paperwarden_qpdf::MAX_SPEC_BYTES`: must fit a pipe's 64 KiB buffer. */
    const val MAX_SPEC_BYTES = 32_768

    /** `ServiceStatus::InvalidRequest` (core/crates/service/src/lib.rs). */
    const val INVALID_REQUEST = 1

    /** `ServiceStatus::AlreadyUsed`. */
    const val ALREADY_USED = 2
}

/** The JNI entry point in the Rust bridge library (`service_jni.rs`). */
internal object RenderNative {
    init {
        System.loadLibrary("paperwarden_bridge")
    }

    @JvmStatic
    external fun render(
        input: Int,
        output: Int,
        page: Int,
        maxWidth: Int,
        maxHeight: Int,
        maxInputBytes: Long,
        maxOutputBytes: Long,
        timeLimitMs: Long,
        memoryBudgetBytes: Long,
    ): Int

    @JvmStatic
    external fun merge(
        output: Int,
        handoff: Int,
        maxInputBytes: Long,
        maxOutputBytes: Long,
        timeLimitMs: Long,
        memoryBudgetBytes: Long,
    ): Int

    @JvmStatic
    external fun ocr(
        input: Int,
        model: Int,
        output: Int,
        maxInputBytes: Long,
        maxOutputBytes: Long,
        timeLimitMs: Long,
        memoryBudgetBytes: Long,
    ): Int

    @JvmStatic
    external fun scan(
        input: Int,
        output: Int,
        maxInputBytes: Long,
        maxOutputBytes: Long,
        timeLimitMs: Long,
        memoryBudgetBytes: Long,
        mode: Int,
    ): Int

    @JvmStatic
    external fun find(
        input: Int,
        output: Int,
        query: Int,
        maxInputBytes: Long,
        maxOutputBytes: Long,
        timeLimitMs: Long,
        memoryBudgetBytes: Long,
    ): Int

    @JvmStatic
    external fun transform(
        input: Int,
        output: Int,
        spec: Int,
        maxInputBytes: Long,
        maxOutputBytes: Long,
        timeLimitMs: Long,
        memoryBudgetBytes: Long,
    ): Int
}
