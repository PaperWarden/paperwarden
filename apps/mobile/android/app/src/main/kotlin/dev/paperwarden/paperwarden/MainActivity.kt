package dev.paperwarden.paperwarden

import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    // One job at a time: each gets its own service process (#59, #80).
    private val renders = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val kept = KeptFiles(this)
    private val picker = PdfPicker(this, kept)
    private val backup = BackupFiles(this, kept)
    private val lock = AppLock(this)
    private val icon = AppIcon(this)

    // Whether a picker, the camera or a prompt of this app is in front of it.
    private var asking = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.paperwarden/render")
            .setMethodCallHandler { call, result ->
                val client = RenderClient(applicationContext)
                val job: () -> Map<String, Any> = when (call.method) {
                    "render" -> parse(call)?.let { request -> { client.render(request) } }
                    "transform" -> parseTransform(call)?.let { request -> { client.transform(request) } }
                    "find" -> parseTransform(call)?.let { request -> { client.find(request) } }
                    "merge" -> parseMerge(call)?.let { request -> { client.merge(request) } }
                    "ocr" -> parseImage(call)?.let { request -> { client.ocr(request) } }
                    "scan" -> parseImage(call)?.let { request -> { client.scan(request) } }
                    else -> return@setMethodCallHandler result.notImplemented()
                } ?: return@setMethodCallHandler result.error("invalid", "missing argument", null)
                renders.execute {
                    val answer = job()
                    main.post { result.success(answer) }
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.paperwarden/picker")
            .setMethodCallHandler(picker::handle)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.paperwarden/backup")
            .setMethodCallHandler(backup::handle)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.paperwarden/lock")
            .setMethodCallHandler(lock::handle)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.paperwarden/library")
            .setMethodCallHandler(kept::handle)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.paperwarden/icon")
            .setMethodCallHandler(icon::handle)
    }

    override fun startActivityForResult(intent: Intent, requestCode: Int, options: Bundle?) {
        super.startActivityForResult(intent, requestCode, options)
        asking = true
    }

    override fun onStop() {
        super.onStop()
        if (!asking && !isChangingConfigurations) icon.apply()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        asking = false
        if (!picker.onActivityResult(requestCode, resultCode, data) &&
            !backup.onActivityResult(requestCode, resultCode, data)
        ) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    override fun onDestroy() {
        picker.close()
        backup.close()
        lock.close()
        renders.shutdown()
        super.onDestroy()
    }

    private fun parse(call: MethodCall): RenderClient.Request? {
        fun long(name: String): Long? = (call.argument<Any>(name) as? Number)?.toLong()
        fun int(name: String): Int? = (call.argument<Any>(name) as? Number)?.toInt()
        return RenderClient.Request(
            input = call.argument<String>("input") ?: return null,
            output = call.argument<String>("output") ?: return null,
            page = int("page") ?: return null,
            maxWidth = int("maxWidth") ?: return null,
            maxHeight = int("maxHeight") ?: return null,
            maxInputBytes = long("maxInputBytes") ?: return null,
            maxOutputBytes = long("maxOutputBytes") ?: return null,
            timeLimitMs = long("timeLimitMs") ?: return null,
            memoryBudgetBytes = long("memoryBudgetBytes") ?: return null,
        )
    }

    private fun parseMerge(call: MethodCall): RenderClient.MergeRequest? {
        fun long(name: String): Long? = (call.argument<Any>(name) as? Number)?.toLong()
        val inputs = (call.argument<List<*>>("inputs") ?: return null).map { it as? String ?: return null }
        return RenderClient.MergeRequest(
            inputs = inputs,
            output = call.argument<String>("output") ?: return null,
            transform = call.argument<ByteArray>("transform") ?: return null,
            maxInputBytes = long("maxInputBytes") ?: return null,
            maxOutputBytes = long("maxOutputBytes") ?: return null,
            timeLimitMs = long("timeLimitMs") ?: return null,
            memoryBudgetBytes = long("memoryBudgetBytes") ?: return null,
        )
    }

    private fun parseImage(call: MethodCall): RenderClient.ImageRequest? {
        fun long(name: String): Long? = (call.argument<Any>(name) as? Number)?.toLong()
        return RenderClient.ImageRequest(
            input = call.argument<String>("input") ?: return null,
            output = call.argument<String>("output") ?: return null,
            maxInputBytes = long("maxInputBytes") ?: return null,
            maxOutputBytes = long("maxOutputBytes") ?: return null,
            timeLimitMs = long("timeLimitMs") ?: return null,
            memoryBudgetBytes = long("memoryBudgetBytes") ?: return null,
            // Scans only (#121); absent for OCR, and for a plain scan.
            mode = (call.argument<Any>("mode") as? Number)?.toInt() ?: 0,
        )
    }

    private fun parseTransform(call: MethodCall): RenderClient.TransformRequest? {
        fun long(name: String): Long? = (call.argument<Any>(name) as? Number)?.toLong()
        return RenderClient.TransformRequest(
            input = call.argument<String>("input") ?: return null,
            output = call.argument<String>("output") ?: return null,
            transform = call.argument<ByteArray>("transform") ?: return null,
            maxInputBytes = long("maxInputBytes") ?: return null,
            maxOutputBytes = long("maxOutputBytes") ?: return null,
            timeLimitMs = long("timeLimitMs") ?: return null,
            memoryBudgetBytes = long("memoryBudgetBytes") ?: return null,
        )
    }
}
