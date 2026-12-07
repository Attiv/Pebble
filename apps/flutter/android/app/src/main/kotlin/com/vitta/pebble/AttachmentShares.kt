package com.vitta.pebble

import android.content.ClipData
import android.content.Context
import android.content.Intent
import androidx.core.content.FileProvider
import java.io.File
import java.nio.file.Files
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class PebbleAttachmentProvider : FileProvider()

internal object AttachmentShares {
    private val io = Executors.newSingleThreadScheduledExecutor()
    private val lifetimeMillis = TimeUnit.MINUTES.toMillis(15)
    private const val BYTE_LIMIT = 100L * 1024 * 1024
    private const val FILE_LIMIT = 32

    data class Prepared(val directory: File, val intent: Intent) {
        val token: String get() = directory.name
    }

    fun canOpenFilename(filename: String): Boolean =
        !filename.startsWith('.') && filename.none { it == '/' || it == '\\' || it.isISOControl() } &&
            filename.substringAfterLast('.', "").lowercase() in setOf(
                "pdf", "txt", "md", "csv", "json", "png", "jpg", "jpeg", "gif", "webp",
                "heic", "heif", "tif", "tiff", "bmp",
            )

    fun prune(context: Context) {
        io.execute { removeExpired(root(context)) }
    }

    fun prepare(
        context: Context,
        filename: String,
        mime: String,
        bytes: ByteArray,
        opening: Boolean = false,
        ready: (Prepared?) -> Unit,
    ) {
        io.execute {
            val share = runCatching { stage(context, filename, mime, bytes, opening) }.getOrNull()
            if (share != null) {
                // The receiving app may open its stream after our activity resumes.
                io.schedule({ share.directory.deleteRecursively() }, lifetimeMillis, TimeUnit.MILLISECONDS)
            }
            ready(share)
        }
    }

    fun discard(share: Prepared) {
        io.execute { share.directory.deleteRecursively() }
    }

    private fun stage(context: Context, filename: String, mime: String, bytes: ByteArray, opening: Boolean): Prepared {
        check(!opening || canOpenFilename(filename))
        val root = root(context)
        root.mkdirs()
        removeExpired(root)
        val entries = checkNotNull(root.listFiles())
        val retained = entries.sumOf { it.listFiles()?.sumOf(File::length) ?: it.length() }
        check(entries.size < FILE_LIMIT && retained + bytes.size <= BYTE_LIMIT)
        val directory = Files.createTempDirectory(root.toPath(), "share-").toFile()
        try {
            val file = File(directory, filename)
            file.writeBytes(bytes)
            val uri = FileProvider.getUriForFile(context, "${context.packageName}.attachment-share", file)
            val intent = Intent(if (opening) Intent.ACTION_VIEW else Intent.ACTION_SEND).apply {
                if (opening) setDataAndType(uri, mime) else {
                    type = mime
                    putExtra(Intent.EXTRA_STREAM, uri)
                }
                clipData = ClipData.newRawUri("Attachment", uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            return Prepared(directory, intent)
        } catch (error: Exception) {
            directory.deleteRecursively()
            throw error
        }
    }

    private fun root(context: Context) = File(context.cacheDir, "attachment-shares")

    private fun removeExpired(root: File) {
        val cutoff = System.currentTimeMillis() - lifetimeMillis
        root.listFiles()?.forEach { entry ->
            if (entry.lastModified() <= cutoff) entry.deleteRecursively()
        }
    }
}
