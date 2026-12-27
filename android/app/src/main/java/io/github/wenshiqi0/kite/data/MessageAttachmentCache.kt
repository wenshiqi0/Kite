package io.github.wenshiqi0.kite.data

import io.github.wenshiqi0.kite.core.AttachmentInfo
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.File
import java.security.MessageDigest

/** A cover can use a verified offline original, but can only fetch a thumbnail. */
internal data class AttachmentCover(val file: File, val original: Boolean)

internal class MessageAttachmentCache(private val filesDir: File, private val cacheDir: File) {
    // A tap should not be queued behind speculative reads for an album.
    private val originals = Mutex()
    private val thumbnails = Mutex()

    suspend fun cover(conversation: String, attachment: AttachmentInfo, fetchThumbnail: suspend () -> ByteArray): AttachmentCover =
        withContext(Dispatchers.IO) {
            thumbnails.withLock {
                val namespace = hash(conversation.toByteArray())
                val original = originalFile(namespace, attachment.id, attachment.generatedImage)
                val thumb = File(cacheDir, "message-thumbnails/$namespace/${attachment.id}")
                when {
                    valid(thumb, limit = 96L * 1024) -> AttachmentCover(thumb, false)
                    valid(original, attachment.size, attachment.generatedImage) -> AttachmentCover(original, true)
                    else -> AttachmentCover(store(thumb, fetchThumbnail()), false)
                }
            }
        }

    suspend fun original(conversation: String, id: String, size: ULong, generated: Boolean, fetch: suspend () -> ByteArray): File =
        withContext(Dispatchers.IO) {
            originals.withLock {
                val file = originalFile(hash(conversation.toByteArray()), id, generated)
                if (valid(file, size, generated)) file else store(file, fetch(), generated)
            }
        }

    private fun originalFile(namespace: String, id: String, generated: Boolean): File {
        require(id.matches(if (generated) Regex("[a-f0-9]{64}") else Regex("[a-f0-9]{32}")))
        val folder = if (generated) "generated-images" else "message-attachments"
        return File(filesDir, "$folder/$namespace/$id")
    }

    private fun hash(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).hex()
    private fun ByteArray.hex() = joinToString("") { "%02x".format(it) }
    private fun checksum(file: File) = File(file.parentFile, "${file.name}.sha256")

    private fun valid(file: File, size: ULong = 0uL, generated: Boolean = false, limit: Long = 25L * 1024 * 1024): Boolean {
        if (!file.isFile || file.length() !in 1..limit || size != 0uL && file.length() != size.toLong()) return false
        val expected = if (generated) file.name else checksum(file).takeIf { it.isFile }?.readText() ?: return false
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { source ->
            val buffer = ByteArray(65536)
            while (true) {
                val count = source.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return digest.digest().hex() == expected
    }

    private fun store(file: File, bytes: ByteArray, generated: Boolean = false): File {
        val root = requireNotNull(file.parentFile).apply { mkdirs() }
        val temporary = File.createTempFile("attachment-", ".tmp", root)
        try {
            temporary.writeBytes(bytes)
            check(temporary.renameTo(file)) { "Could not cache attachment" }
            if (!generated) checksum(file).writeText(hash(bytes))
            return file
        } finally { temporary.delete() }
    }
}
