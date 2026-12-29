package ani.baka

import android.app.Activity
import android.content.ContentValues
import android.content.ContentUris
import android.content.Intent
import android.media.MediaMetadataRetriever
import android.graphics.Bitmap
import org.json.JSONObject
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.util.Size
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.Locale
import kotlin.concurrent.thread

object FrameStore {
    private const val PREFIX = "Baka-2x-"
    private const val MIME = "video/x-matroska"
    // VOLUME_EXTERNAL is a synthetic read-only view, not an insert destination.
    private fun downloads() = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    @Volatile private var cancelled = false
    // App-owned persistent storage, never indexed by MediaStore.
    private fun library(activity: Activity) = File(activity.filesDir, "frame-library")
    private fun privateRows(activity: Activity): List<Map<String, Any>> =
        library(activity).listFiles().orEmpty().mapNotNull { dir ->
            if (!dir.isDirectory || dir.name.startsWith(".")) return@mapNotNull null
            runCatching {
                val meta = JSONObject(File(dir, "metadata.json").readText())
                val video = File(dir, "video.mkv")
                val photo = File(dir, "cover.jpg")
                require(video.isFile && video.length() == meta.getLong("size") && video.length() > 0)
                mutableMapOf<String, Any>(
                    "id" to dir.name, "sourceId" to meta.getString("sourceId"),
                    "title" to meta.getString("title"), "episode" to meta.optString("episode"),
                    "fps" to meta.getString("fps"), "backend" to meta.optString("backend"),
                    "size" to video.length(), "path" to video.absolutePath,
                    "created" to meta.getLong("created")
                ).apply { if (photo.isFile) put("coverPath", photo.absolutePath) }
            }.getOrNull()
        }.sortedByDescending { it["created"] as Long }

    private fun cover(video: File, target: File) {
        runCatching {
            val r = MediaMetadataRetriever()
            try {
                r.setDataSource(video.absolutePath)
                val duration = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0
                val bitmap = r.getScaledFrameAtTime(minOf(duration * 100, 30_000_000L), MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 240, 135)
                if (bitmap != null) {
                    try { target.outputStream().use { bitmap.compress(Bitmap.CompressFormat.JPEG, 85, it) } }
                    finally { bitmap.recycle() }
                }
            } finally { r.release() }
        }
    }

    private fun galleryExport(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        thread {
            val resolver = activity.applicationContext.contentResolver
            var uri: android.net.Uri? = null
            try {
                val id = call.arguments as? String ?: throw IOException()
                val row = privateRows(activity).firstOrNull { it["id"] == id } ?: throw IOException()
                val source = File(row["path"] as String)
                val name = ((row["title"] as String) + " " + row["episode"] + " " + row["fps"])
                    .map { if (it in "/\\:*?\"<>|") '_' else it }.joinToString("").take(90) + ".mkv"
                val values = ContentValues().apply {
                    put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                    put(MediaStore.MediaColumns.MIME_TYPE, MIME)
                    put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_MOVIES + "/Baka")
                    put(MediaStore.MediaColumns.IS_PENDING, 1)
                }
                val target = resolver.insert(MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), values)
                    ?: throw IOException()
                uri = target
                resolver.openOutputStream(target, "w")!!.use { out ->
                    source.inputStream().use { input -> FrameCopy.copy(input, out, source.length()) { false } }
                }
                values.clear()
                values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                if (resolver.update(target, values, null, null) != 1) throw IOException()
                uri = null
                activity.runOnUiThread { result.success(null) }
            } catch (e: Exception) {
                uri?.let { runCatching { resolver.delete(it, null, null) } }
                activity.runOnUiThread { result.error("gallery", "导入相册失败，请检查存储空间", null) }
            }
        }
    }

    fun handle(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 29) {
            result.error("version", "另存需要 Android 10 或以上", null)
            return
        }
        if (call.method == "exportGallery2x") return galleryExport(activity, call, result)
        if (call.method == "list2x" || call.method == "play2x") {
            val resolver = activity.applicationContext.contentResolver
            val collection = downloads()
            val columns = arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.SIZE)
            val where = "${MediaStore.MediaColumns.RELATIVE_PATH} = ? AND " +
                "${MediaStore.MediaColumns.DISPLAY_NAME} LIKE ? AND " +
                "${MediaStore.MediaColumns.IS_PENDING} = 0"
            val args = arrayOf(Environment.DIRECTORY_DOWNLOADS + "/Baka/", "$PREFIX%")
            if (call.method == "play2x") {
                try {
                    val id = (call.arguments as Number).toLong()
                    val found = resolver.query(collection, columns,
                        "$where AND ${MediaStore.MediaColumns._ID} = ?", args + id.toString(), null)
                        ?.use { it.moveToFirst() } == true
                    if (!found) throw IOException("成品已不存在")
                    activity.startActivity(Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(ContentUris.withAppendedId(collection, id), "video/*")
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    })
                    result.success(null)
                } catch (e: Exception) {
                    result.error("play2x", e.message?.takeIf { it == "成品已不存在" }
                        ?: "未找到可播放 MKV 的播放器，请从下载/Baka 打开", null)
                }
            } else {
                thread {
                    try {
                        val rows = privateRows(activity).toMutableList()
                        runCatching { resolver.query(collection, columns, where, args,
                            "${MediaStore.MediaColumns.DATE_ADDED} DESC")?.use {
                            while (it.moveToNext()) {
                                val id = it.getLong(0)
                                val row = mutableMapOf<String, Any>(
                                    "id" to id, "title" to it.getString(1),
                                    "size" to it.getLong(2), "legacy" to true)
                                val cover = File(activity.cacheDir, "frame-legacy-$id.jpg")
                                if (!cover.isFile) runCatching {
                                    val bitmap = resolver.loadThumbnail(ContentUris.withAppendedId(collection, id), Size(240, 135), null)
                                    try { cover.outputStream().use { out -> bitmap.compress(Bitmap.CompressFormat.JPEG, 85, out) } }
                                    finally { bitmap.recycle() }
                                }
                                if (cover.isFile) row["coverPath"] = cover.absolutePath
                                rows += row
                            }
                        }
                        }
                        activity.runOnUiThread { result.success(rows) }
                    } catch (e: Exception) {
                        activity.runOnUiThread { result.error("list2x", "无法读取补帧成品", null) }
                    }
                }
            }
            return
        }
        if (call.method == "anvil48") return Anvil.start(activity, call, result)
        if (call.method == "encoder48") {
            val width = call.argument<Int>("width") ?: 0
            val height = call.argument<Int>("height") ?: 0
            val fps = call.argument<Double>("fps") ?: 0.0
            val requested = call.argument<Int>("bitrate") ?: 0
            val selected = runCatching {
                if (width <= 0 || height <= 0 || fps <= 0 || requested <= 0) null
                else MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
                    .firstNotNullOfOrNull { codec ->
                        // Only expose actual hardware encoders. Prefer the Qualcomm vendor path.
                        if (!codec.isEncoder || !codec.isHardwareAccelerated ||
                            !codec.name.lowercase().let { it.startsWith("c2.qti.") || it.startsWith("omx.qcom.") }) null
                        else runCatching {
                            val c = codec.getCapabilitiesForType("video/avc")
                            val video = c.videoCapabilities
                            val encoder = c.encoderCapabilities
                            val format = when {
                                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar in c.colorFormats -> "nv12"
                                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Planar in c.colorFormats -> "yuv420p"
                                else -> null
                            }
                            if (format == null || video == null || encoder == null ||
                                !video.areSizeAndRateSupported(width, height, fps) ||
                                !video.bitrateRange.contains(requested) ||
                                !encoder.isBitrateModeSupported(
                                    MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR)) null
                            else mapOf("name" to codec.name, "pixelFormat" to format, "bitrate" to requested)
                        }.getOrNull()
                    }
            }.getOrNull()
            result.success(selected)
            return
        }
        if (call.method == "cancel48") {
            Anvil.stop()
            cancelled = true
            result.success(null)
            return
        }
        val volume = activity.filesDir
        if (call.method == "space48") {
            val estimate = (call.arguments as Number).toLong()
            if (!FrameCopy.fits(minOf(volume.usableSpace, activity.cacheDir.usableSpace), estimate))
                result.error("space", "空间不足，需预留临时文件和成品空间", null)
            else result.success(null)
            return
        }
        cancelled = false
        thread {
            val source = File(call.argument<String>("path").orEmpty())
            var stage = "validate"
            try {
                val rateParts = call.argument<String>("fps").orEmpty().split('/')
                if (rateParts.size != 2) throw IOException("帧率无效")
                val rn = rateParts[0].toIntOrNull() ?: throw IOException("帧率无效")
                val rd = rateParts[1].toIntOrNull() ?: throw IOException("帧率无效")
                if (rn !in 1..96000 || rd !in 1..1001 || rn.toDouble() / rd !in 23.9..96.0)
                    throw IOException("帧率无效")
                val rate = String.format(Locale.US, "%.3f", rn.toDouble() / rd)
                    .trimEnd('0').trimEnd('.') + "fps"
                val title = call.argument<String>("title").orEmpty().take(300).ifBlank { "视频" }
                val episode = call.argument<String>("episode").orEmpty().take(200)
                val sourceId = call.argument<String>("sourceId").orEmpty()
                if (sourceId.isBlank()) throw IOException("无效来源")
                val backend = call.argument<String>("backend").orEmpty()
                val length = source.length()
                if (length <= 0 || !source.canonicalFile.toPath().startsWith(activity.cacheDir.canonicalFile.toPath()))
                    throw IOException("无效临时文件")
                val root = library(activity)
                if (!root.exists() && !root.mkdirs()) throw IOException("无法创建成品库")
                if (root.usableSpace < length) throw IOException("空间不足")
                val id = UUID.randomUUID().toString()
                val staging = File(root, ".$id")
                if (!staging.mkdir()) throw IOException("无法创建临时目录")
                var published = false
                try {
                    stage = "copy"
                    val video = File(staging, "video.mkv")
                    video.outputStream().use { out ->
                        source.inputStream().use { input -> FrameCopy.copy(input, out, length) { cancelled } }
                        out.fd.sync()
                    }
                    if (cancelled || video.length() != length) throw IOException()
                    stage = "metadata"
                    val meta = JSONObject().apply {
                        put("sourceId", sourceId)
                        put("title", title)
                        put("episode", episode)
                        put("fps", rate)
                        put("backend", backend)
                        put("size", length)
                        put("created", System.currentTimeMillis())
                    }
                    File(staging, "metadata.json").writeText(meta.toString())
                    cover(video, File(staging, "cover.jpg"))
                    if (cancelled) throw IOException()
                    stage = "publish"
                    published = staging.renameTo(File(root, id))
                    if (!published) throw IOException()
                } finally {
                    if (!published) staging.deleteRecursively()
                }
                activity.runOnUiThread { result.success(null) }
            } catch (e: Exception) {
                val msg = when {
                    cancelled -> "已取消"
                    e.message?.contains("ENOSPC") == true || volume.usableSpace < source.length() -> "空间不足"
                    stage == "validate" -> "成品临时文件校验失败"
                    stage == "metadata" -> "无法保存成品信息"
                    stage == "open" -> "无法打开成品写入"
                    stage == "copy" -> "写入成品失败"
                    else -> "成品发布失败"
                }
                // Avoid exposing paths, media URLs, or credentials in exported logs.
                val details = mapOf("stage" to stage, "exception" to e.javaClass.simpleName,
                    "sourceBytes" to source.length(), "freeBytes" to volume.usableSpace,
                    "volume" to "app-private")
                activity.runOnUiThread { result.error("save", msg, details) }
            }
        }
    }
}
