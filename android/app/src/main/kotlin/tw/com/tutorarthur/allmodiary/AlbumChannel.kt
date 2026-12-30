package tw.com.tutorarthur.allmodiary

import android.content.ContentValues
import android.content.Context
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.system.ErrnoException
import android.system.OsConstants
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.FileInputStream
import java.io.FileNotFoundException
import java.io.IOException
import java.util.concurrent.Executors

/**
 * Puts a copy of one of the app's files into the phone's photo album, in an album of the app's name
 * (Pictures/全心日記).
 *
 * - Adding to the album needs no permission from Android 10 on (minSdk is 30), and gives the app no look at
 *   anything else in it.
 * - The copy is the user's: nothing in the app deletes it, and it stays when the app is removed.
 * - The entry is hidden (IS_PENDING) until the whole file is there: a copy that breaks off never shows up in the
 *   album as half a picture.
 */
class AlbumChannel(private val context: Context) {
    private val main = Handler(Looper.getMainLooper())

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "tw.com.tutorarthur.allmodiary/album").setMethodCallHandler { call, result ->
            if (call.method != "save") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val path = call.argument<String>("path")!!
            val name = call.argument<String>("name")!!
            val mime = call.argument<String>("mime")!!
            background.execute {
                val problem = try {
                    save(path, name, mime)
                    null
                } catch (e: Throwable) {
                    e
                }
                main.post {
                    if (problem == null) result.success(null)
                    else result.error(codeOf(problem), problem.javaClass.simpleName, null)
                }
            }
        }
    }

    private fun save(path: String, name: String, mime: String) {
        // Opened before anything else: the sync may delete or move the file at any moment, and an open one can still
        // be read to its end.
        FileInputStream(path).use { from ->
            val files = context.contentResolver
            val album = if (mime.startsWith("video/")) MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            else MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            val entry = files.insert(album, ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/$ALBUM")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }) ?: throw IOException("no entry")
            try {
                (files.openOutputStream(entry) ?: throw IOException("no stream")).use { from.copyTo(it, 64 * 1024) }
                files.update(entry, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
            } catch (e: Throwable) {
                runCatching { files.delete(entry, null, null) }
                throw e
            }
        }
    }

    private fun codeOf(e: Throwable): String = when {
        e is FileNotFoundException -> "gone"
        (e.cause as? ErrnoException)?.errno == OsConstants.ENOSPC -> "no_room"
        else -> "save_failed"
    }

    private companion object {
        const val ALBUM = "全心日記"

        /** One copy after another, never on the main thread: an original can be 100 MB. */
        val background = Executors.newSingleThreadExecutor()
    }
}
