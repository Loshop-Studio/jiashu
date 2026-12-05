package cn.jiashu.jiashu

import android.app.Activity
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.media.ExifInterface
import android.net.Uri
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import kotlin.math.min

class MainActivity : FlutterActivity() {
    private var picker: MethodChannel.Result? = null
    private val pickAttachmentRequest = 7641
    private val pickPdfRequest = 7642
    private val savePdfRequest = 7643
    private var exportPath: String? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "cn.jiashu/update")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "installed" -> {
                            val info = packageManager.getPackageInfo(packageName, 0)
                            result.success(mapOf("code" to info.versionCode, "name" to info.versionName,
                                "arm64" to android.os.Build.SUPPORTED_ABIS.contains("arm64-v8a")))
                        }
                        "open" -> {
                            val url = call.arguments as String
                            require(url.startsWith("https://github.com/nickfox395/jiashu/releases/download/"))
                            startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("update", "无法打开更新", null)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "cn.jiashu/pdf")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "cacheDir" -> result.success(cacheDir.absolutePath)
                    "copyPicked" -> Thread {
                        val copied = runCatching {
                            val uri = Uri.parse(call.argument<String>("uri")!!)
                            require(uri.scheme == "content" || uri.scheme == "file")
                            val dest = PdfDocument.cachedFile(cacheDir, call.argument<String>("path")!!)
                            contentResolver.openInputStream(uri)!!.use { input ->
                                dest.outputStream().use { output -> input.copyTo(output) }
                            }
                        }
                        runOnUiThread { copied.fold({ result.success(null) }, {
                            result.error("pdf-read", "无法读取这份 PDF，请确认文件已下载，或从文件管理器重新选择", null)
                        }) }
                    }.start()
                    "pickDigest" -> chooseDocument(result, pickPdfRequest, "application/pdf")
                    "saveOriginal" -> {
                        if (picker != null) {
                            result.error("busy", "正在选择文件", null)
                        } else {
                            exportPath = call.argument<String>("path")
                            chooseDocument(result, savePdfRequest, "application/pdf", call.argument<String>("name"))
                        }
                    }
                    "render" -> Thread {
                        val page = runCatching {
                            PdfDocument.render(cacheDir, call.argument<String>("path")!!, call.argument<Int>("index")!!)
                        }
                        runOnUiThread { page.fold({ result.success(it) }, {
                            result.error("pdf", "无法打开此页，PDF 可能已加密或损坏", null)
                        }) }
                    }.start()
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "cn.jiashu/attachment")
            .setMethodCallHandler { call, result ->
                if (call.method != "pick") {
                    result.notImplemented()
                } else {
                    chooseDocument(result, pickAttachmentRequest, "*/*")
                }
            }
    }

    private fun chooseDocument(result: MethodChannel.Result, request: Int, mime: String, name: String? = null) {
        if (picker != null) {
            result.error("busy", "正在选择文件", null)
            return
        }
        picker = result
        try {
            val action = if (request == savePdfRequest) Intent.ACTION_CREATE_DOCUMENT else Intent.ACTION_OPEN_DOCUMENT
            startActivityForResult(Intent(action).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = mime
                if (request == pickAttachmentRequest) {
                    putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/*", "application/pdf"))
                }
                if (name != null) putExtra(Intent.EXTRA_TITLE, name)
            }, request)
        } catch (e: Exception) {
            picker = null
            exportPath = null
            result.error("picker", "未能打开系统文件选择器", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode !in listOf(pickAttachmentRequest, pickPdfRequest, savePdfRequest)) return
        val result = picker ?: return
        val source = exportPath
        exportPath = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            picker = null
            result.success(null)
            return
        }
        Thread {
            val file = runCatching {
                when (requestCode) {
                    pickPdfRequest -> contentResolver.openInputStream(uri)!!.use { PdfDocument.digest(it) }
                    savePdfRequest -> {
                        PdfDocument.cachedFile(cacheDir, source!!).inputStream().use { input ->
                            contentResolver.openOutputStream(uri, "wt")!!.use { out -> input.copyTo(out) }
                        }
                        true
                    }
                    else -> pickAttachment(uri)
                }
            }
            runOnUiThread {
                picker = null
                file.fold(
                    { result.success(it) },
                    { result.error("file", if (requestCode == savePdfRequest) "保存失败，请重新选择位置" else "无法读取所选文件，请重新选择", null) }
                )
            }
        }.start()
    }

    private fun pickAttachment(uri: Uri): Map<String, Any> {
        val resolver = contentResolver
        val name = runCatching {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            }
        }.getOrNull().orEmpty()
        val mime = runCatching { resolver.getType(uri) }.getOrNull()
        val pdf = PdfDocument.matches(name, mime) { resolver.openInputStream(uri)!! }
        if (pdf) return mapOf("kind" to "pdf", "name" to name, "uri" to uri.toString())
        return prepareImage(uri, name)
    }

    private fun prepareImage(uri: Uri, name: String): Map<String, Any> {
        val resolver = contentResolver
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        resolver.openInputStream(uri)!!.use { BitmapFactory.decodeStream(it, null, opts) }
        require(opts.outWidth > 0 && opts.outHeight > 0)
        opts.inSampleSize = 1
        while (maxOf(opts.outWidth, opts.outHeight) / opts.inSampleSize > 4096 ||
            opts.outWidth.toLong() * opts.outHeight / opts.inSampleSize / opts.inSampleSize > 8_000_000) {
            opts.inSampleSize *= 2
        }
        val orientation = runCatching {
            resolver.openInputStream(uri)!!.use {
                ExifInterface(it).getAttributeInt(ExifInterface.TAG_ORIENTATION, 1)
            }
        }.getOrDefault(1)
        opts.inJustDecodeBounds = false
        val source = resolver.openInputStream(uri)!!.use { BitmapFactory.decodeStream(it, null, opts) }
            ?: error("decode")
        try {
            // Match the native notebook page used by the tablet editor.
            val page = Bitmap.createBitmap(1920, 2184, Bitmap.Config.ARGB_8888)
            try {
                val canvas = Canvas(page)
                canvas.drawColor(Color.WHITE)
                val swap = orientation in 5..8
                val scale = min(
                    page.width.toFloat() / (if (swap) source.height else source.width),
                    page.height.toFloat() / (if (swap) source.width else source.height)
                )
                canvas.translate(page.width / 2f, page.height / 2f)
                canvas.scale(scale, scale)
                if (orientation in listOf(2, 4, 5, 7)) canvas.scale(-1f, 1f)
                canvas.rotate(when (orientation) {
                    3, 4 -> 180f
                    5, 6 -> 90f
                    7, 8 -> -90f
                    else -> 0f
                })
                val w = source.width / 2f
                val h = source.height / 2f
                canvas.drawBitmap(source, null, RectF(-w, -h, w, h), Paint(Paint.FILTER_BITMAP_FLAG))
                val buffer = ByteArrayOutputStream()
                check(page.compress(Bitmap.CompressFormat.PNG, 100, buffer))
                return mapOf("kind" to "image", "name" to name, "png" to buffer.toByteArray())
            } finally {
                page.recycle()
            }
        } finally {
            source.recycle()
        }
    }
}
