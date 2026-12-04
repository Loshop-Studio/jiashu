package cn.jiashu.jiashu

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.security.MessageDigest
import kotlin.math.roundToInt

internal object PdfDocument {
    fun matches(name: String, mime: String?, open: () -> InputStream): Boolean {
        if (mime.equals("application/pdf", ignoreCase = true) || name.endsWith(".pdf", ignoreCase = true)) return true
        // A provider may return a generic MIME type and a display name without a suffix.
        return open().buffered().use { stream -> "%PDF-".all { stream.read() == it.code } }
    }

    fun digest(input: InputStream): String {
        val sha = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(64 * 1024)
        while (true) {
            val n = input.read(buffer)
            if (n < 0) break
            sha.update(buffer, 0, n)
        }
        return sha.digest().joinToString("") { "%02x".format(it) }
    }

    fun cachedFile(cache: File, path: String): File {
        val file = File(path).canonicalFile
        require(file.parentFile?.parentFile == cache.canonicalFile &&
            file.parentFile!!.name.startsWith("jiashu-pdf-") && file.name == "original.pdf")
        return file
    }

    fun render(cache: File, path: String, index: Int): Map<String, Any> {
        val file = cachedFile(cache, path)
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY).use { fd ->
            PdfRenderer(fd).use { renderer ->
                renderer.openPage(index).use { page ->
                    val scale = 1800.0 / maxOf(page.width, page.height)
                    val bitmap = Bitmap.createBitmap(
                        maxOf(1, (page.width * scale).roundToInt()),
                        maxOf(1, (page.height * scale).roundToInt()), Bitmap.Config.ARGB_8888
                    )
                    try {
                        bitmap.eraseColor(Color.WHITE)
                        page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                        val png = ByteArrayOutputStream()
                        check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, png))
                        mapOf("pages" to renderer.pageCount, "png" to png.toByteArray())
                    } finally {
                        bitmap.recycle()
                    }
                }
            }
        }
    }
}
