package io.github.wenshiqi0.kite.ui

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.graphics.drawable.AnimatedImageDrawable
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.os.Build
import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.core.renderAttachmentSvg
import java.io.File
import java.io.IOException
import kotlin.math.roundToInt

private const val PREVIEW_EDGE = 2048

internal sealed interface AttachmentImage {
    data class Still(val bitmap: Bitmap) : AttachmentImage
    data class Animated(val drawable: Drawable) : AttachmentImage
}

/** Shared image decoding for uploads, model output and full-screen previews. */
internal fun decodeAttachmentImage(file: File, attachment: AttachmentInfo, maxPixels: Int = PREVIEW_EDGE): Bitmap? {
    if (isSvgAttachment(attachment.mime, attachment.name)) {
        val png = renderAttachmentSvg(file.readBytes(), maxPixels.toUInt()) ?: return null
        return BitmapFactory.decodeByteArray(png, 0, png.size)
    }
    return decodeAttachmentBitmap(file, maxPixels)
}

internal fun decodeAttachmentBitmap(file: File, maxPixels: Int): Bitmap? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(file.path, bounds)
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
    var sample = 1
    while (maxOf(bounds.outWidth, bounds.outHeight) / sample > maxPixels) sample *= 2
    return BitmapFactory.decodeFile(file.path, BitmapFactory.Options().apply { inSampleSize = sample })
}

internal fun decodeFullAttachmentImage(file: File, attachment: AttachmentInfo): AttachmentImage? {
    val extension = attachment.name.substringAfterLast('.', "").lowercase()
    val mime = attachmentMimeType(attachment.mime)
    if (Build.VERSION.SDK_INT >= 28 && (extension in listOf("gif", "webp") || mime in listOf("image/gif", "image/webp"))) {
        val drawable = try {
            ImageDecoder.decodeDrawable(ImageDecoder.createSource(file)) { decoder, info, _ ->
                val width = info.size.width
                val height = info.size.height
                val scale = minOf(1.0, PREVIEW_EDGE.toDouble() / maxOf(width, height))
                decoder.setTargetSize((width * scale).roundToInt().coerceAtLeast(1), (height * scale).roundToInt().coerceAtLeast(1))
            }
        } catch (_: IOException) { null }
        when (drawable) {
            is AnimatedImageDrawable -> return AttachmentImage.Animated(drawable)
            is BitmapDrawable -> return AttachmentImage.Still(drawable.bitmap)
        }
    }
    return decodeAttachmentImage(file, attachment)?.let { AttachmentImage.Still(it) }
}
