package com.alldown.app.alldown

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Bundle
import androidx.core.content.FileProvider
import com.alldown.app.alldown.audio.AudioFxManager
import com.alldown.app.alldown.audio.MediaSessionManager
import com.alldown.app.alldown.service.AllDownMediaBrowserService
import com.alldown.app.alldown.service.DownloadForegroundService
import com.alldown.app.alldown.video.VideoEditorHelper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import androidx.media3.common.Player
import androidx.media3.common.C
import androidx.media3.exoplayer.ExoPlayer
import io.flutter.plugins.videoplayer.VideoPlayerPlugin
import io.flutter.plugins.videoplayer.VideoPlayer
import android.util.LongSparseArray
import java.util.Collections
import java.util.WeakHashMap
import java.io.File
import java.io.FileOutputStream
import java.net.CookieHandler
import java.net.CookieManager
import java.net.CookiePolicy
import java.net.HttpURLConnection
import java.net.URL
import android.webkit.WebView
import org.json.JSONObject
import kotlin.concurrent.thread
import com.alldown.app.alldown.audio.ExternalFolderManager

class MainActivity : FlutterActivity() {
    private val CHANNEL = "com.alldown.app/downloader"
    private val REQUEST_CODE_PICK_FOLDER = 9921
    private var pendingFolderResult: MethodChannel.Result? = null
    private var sharedUrl: String? = null
    private var methodChannel: MethodChannel? = null
    private var headlessWebView: WebView? = null
    private val audioFxManager = AudioFxManager()
    private var mediaSessionManager: MediaSessionManager? = null
    private val listenedExoPlayers = Collections.newSetFromMap(WeakHashMap<ExoPlayer, Boolean>())
    private var appAudioSessionId: Int = 0

    private fun getOrCreateAudioSessionId(): Int {
        if (appAudioSessionId == 0) {
            val am = getSystemService(Context.AUDIO_SERVICE) as? android.media.AudioManager
            appAudioSessionId = am?.generateAudioSessionId() ?: 0
        }
        return appAudioSessionId
    }

    private fun syncActiveAudioSession(): Int {
        val targetSessionId = getOrCreateAudioSessionId()
        if (targetSessionId > 0) {
            audioFxManager.updateAudioSessionId(targetSessionId)
        }
        try {
            val engine = flutterEngine ?: return targetSessionId
            val plugin = engine.plugins.get(VideoPlayerPlugin::class.java) ?: return targetSessionId
            val field = VideoPlayerPlugin::class.java.getDeclaredField("videoPlayers")
            field.isAccessible = true
            val players = field.get(plugin) as? LongSparseArray<*> ?: return targetSessionId
            if (players.size() > 0) {
                for (i in 0 until players.size()) {
                    val vp = players.valueAt(i) ?: continue
                    val exoField = VideoPlayer::class.java.getDeclaredField("exoPlayer")
                    exoField.isAccessible = true
                    val exo = exoField.get(vp) as? ExoPlayer ?: continue

                    if (targetSessionId > 0 && exo.audioSessionId != targetSessionId) {
                        try {
                            exo.setAudioSessionId(targetSessionId)
                            android.util.Log.d("MainActivity", "Explicitly set ExoPlayer audioSessionId to $targetSessionId")
                        } catch (e: Exception) {
                            android.util.Log.w("MainActivity", "Failed to setAudioSessionId: ${e.message}")
                        }
                    }

                    if (!listenedExoPlayers.contains(exo)) {
                        listenedExoPlayers.add(exo)
                        exo.addListener(object : Player.Listener {
                            override fun onAudioSessionIdChanged(audioSessionId: Int) {
                                if (audioSessionId != 0 && audioSessionId != C.AUDIO_SESSION_ID_UNSET) {
                                    audioFxManager.updateAudioSessionId(audioSessionId)
                                }
                            }
                        })
                    }

                    val activeId = if (exo.audioSessionId != 0 && exo.audioSessionId != C.AUDIO_SESSION_ID_UNSET) {
                        exo.audioSessionId
                    } else {
                        targetSessionId
                    }
                    if (activeId > 0) {
                        audioFxManager.updateAudioSessionId(activeId)
                        return activeId
                    }
                }
            }
        } catch (e: Exception) {
            android.util.Log.w("MainActivity", "syncActiveAudioSession error: ${e.message}")
        }
        return targetSessionId
    }

    inner class HeadlessWebBridge {
        private var callback: ((Int, String) -> Unit)? = null

        fun setCallback(cb: (Int, String) -> Unit) {
            this.callback = cb
        }

        @android.webkit.JavascriptInterface
        fun postResult(code: Int, body: String) {
            callback?.invoke(code, body)
        }
    }
    private val webBridge = HeadlessWebBridge()

    private fun getOrCreateHeadlessWebView(): WebView {
        if (headlessWebView == null) {
            headlessWebView = WebView(this).apply {
                settings.javaScriptEnabled = true
                settings.domStorageEnabled = true
                settings.allowFileAccess = true
                settings.allowContentAccess = true
                settings.allowUniversalAccessFromFileURLs = true
                settings.allowFileAccessFromFileURLs = true
                settings.userAgentString = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"
                webChromeClient = object : android.webkit.WebChromeClient() {
                    override fun onConsoleMessage(cm: android.webkit.ConsoleMessage?): Boolean {
                        android.util.Log.d("AllDownWV", "JS [${cm?.messageLevel()}]: ${cm?.message()}")
                        return true
                    }
                }
                addJavascriptInterface(webBridge, "AllDownBridge")
                loadDataWithBaseURL("https://www.dailymotion.com", "<html><body><h1>AllDown</h1></body></html>", "text/html", "UTF-8", null)
            }
        }
        return headlessWebView!!
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        try {
            System.setProperty("java.net.preferIPv4Stack", "true")
            System.setProperty("java.net.preferIPv6Addresses", "false")
            if (CookieHandler.getDefault() == null) {
                CookieHandler.setDefault(CookieManager(null, CookiePolicy.ACCEPT_ALL))
            }
            getOrCreateHeadlessWebView()
        } catch (_: Exception) {}
        handleIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIntent(intent)
        sharedUrl?.let { url ->
            methodChannel?.invokeMethod("onUrlShared", url)
        }
    }

    private fun handleIntent(intent: Intent?) {
        if (intent?.action == Intent.ACTION_SEND && (intent.type?.startsWith("text/") == true || intent.type == "text/plain")) {
            val sharedText = intent.getStringExtra(Intent.EXTRA_TEXT)
            if (!sharedText.isNullOrEmpty()) {
                val extracted = extractUrl(sharedText)
                sharedUrl = extracted ?: sharedText
            }
        } else if (intent?.action == Intent.ACTION_VIEW) {
            val dataStr = intent.dataString
            if (!dataStr.isNullOrEmpty()) {
                sharedUrl = dataStr
            }
        }
    }

    private fun extractUrl(text: String): String? {
        val urlPattern = "https?://[^\\s]+".toRegex()
        return urlPattern.find(text)?.value
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).apply {
            AllDownMediaBrowserService.channel = this
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "getSharedUrl" -> {
                        val current = sharedUrl
                        sharedUrl = null
                        result.success(current)
                    }
                    "startForegroundService" -> {
                        val title = call.argument<String>("title") ?: "Downloading media..."
                        DownloadForegroundService.startService(applicationContext, title)
                        result.success(true)
                    }
                    "updateNotificationProgress" -> {
                        val title = call.argument<String>("title") ?: "Downloading..."
                        val progress = call.argument<Int>("progress") ?: 0
                        val speed = call.argument<String>("speed") ?: ""
                        val eta = call.argument<String>("eta") ?: ""
                        DownloadForegroundService.updateProgress(applicationContext, title, progress, speed, eta)
                        result.success(true)
                    }
                    "stopForegroundService" -> {
                        DownloadForegroundService.stopService(applicationContext)
                        result.success(true)
                    }
                    "showCompletionNotification" -> {
                        val title = call.argument<String>("title") ?: "Media file saved"
                        DownloadForegroundService.showCompletionNotification(applicationContext, title)
                        result.success(true)
                    }
                    "isWifiConnected" -> {
                        result.success(isWifiOrEthernetConnected())
                    }
                    "openFile" -> {
                        val path = call.argument<String>("path")
                        if (path != null) {
                            openFileIntent(path)
                            result.success(true)
                        } else {
                            result.error("INVALID_PATH", "Path is required", null)
                        }
                    }
                    "installApk" -> {
                        val path = call.argument<String>("path")
                        if (path != null) {
                            val success = installApkIntent(path)
                            result.success(success)
                        } else {
                            result.error("INVALID_PATH", "Path is required", null)
                        }
                    }
                    "openFolder" -> {
                        val path = call.argument<String>("path")
                        if (path != null) {
                            openFolderIntent(path)
                            result.success(true)
                        } else {
                            result.error("INVALID_PATH", "Path is required", null)
                        }
                    }
                    "trimVideo" -> {
                        val input = call.argument<String>("inputPath")
                        val output = call.argument<String>("outputPath")
                        val startMs = (call.argument<Number>("startMs"))?.toLong() ?: 0L
                        val endMs = (call.argument<Number>("endMs"))?.toLong() ?: 0L
                        if (input != null && output != null) {
                            VideoEditorHelper.cropAndTrimVideo(
                                context = applicationContext,
                                inputPath = input,
                                outputPath = output,
                                startMs = startMs,
                                endMs = endMs,
                                cropRatio = "original"
                            ) { success, error ->
                                if (success) {
                                    result.success(true)
                                } else {
                                    result.error("TRIM_ERROR", error ?: "Failed to trim video", null)
                                }
                            }
                        } else {
                            result.error("INVALID_ARGS", "Missing paths", null)
                        }
                    }
                    "extractAudio" -> {
                        val input = call.argument<String>("inputPath")
                        val output = call.argument<String>("outputPath")
                        val startMs = (call.argument<Number>("startMs"))?.toLong() ?: 0L
                        val endMs = (call.argument<Number>("endMs"))?.toLong() ?: 0L
                        if (input != null && output != null) {
                            VideoEditorHelper.extractAndTrimAudio(
                                context = applicationContext,
                                inputPath = input,
                                outputPath = output,
                                startMs = startMs,
                                endMs = endMs
                            ) { success, error ->
                                if (success) {
                                    result.success(true)
                                } else {
                                    result.error("AUDIO_EXTRACT_ERROR", error ?: "Failed to extract audio", null)
                                }
                            }
                        } else {
                            result.error("INVALID_ARGS", "Missing paths", null)
                        }
                    }
                    "muxVideoAndAudio" -> {
                        val videoPath = call.argument<String>("videoPath")
                        val audioPath = call.argument<String>("audioPath")
                        val outputPath = call.argument<String>("outputPath")
                        if (videoPath != null && audioPath != null && outputPath != null) {
                            VideoEditorHelper.muxVideoAndAudio(
                                context = applicationContext,
                                videoPath = videoPath,
                                audioPath = audioPath,
                                outputPath = outputPath
                            ) { success, error ->
                                if (success) {
                                    result.success(true)
                                } else {
                                    result.error("MUX_ERROR", error ?: "Failed to mux video and audio", null)
                                }
                            }
                        } else {
                            result.error("INVALID_ARGS", "Missing videoPath, audioPath or outputPath", null)
                        }
                    }
                    "cropVideo" -> {
                        val input = call.argument<String>("inputPath")
                        val output = call.argument<String>("outputPath")
                        val startMs = (call.argument<Number>("startMs"))?.toLong() ?: 0L
                        val endMs = (call.argument<Number>("endMs"))?.toLong() ?: 0L
                        val ratio = call.argument<String>("cropRatio") ?: "original"
                        val zoom = (call.argument<Number>("zoom"))?.toFloat() ?: 1.0f
                        val panX = (call.argument<Number>("panX"))?.toFloat() ?: 0.0f
                        val panY = (call.argument<Number>("panY"))?.toFloat() ?: 0.0f
                        if (input != null && output != null) {
                            VideoEditorHelper.cropAndTrimVideo(
                                context = applicationContext,
                                inputPath = input,
                                outputPath = output,
                                startMs = startMs,
                                endMs = endMs,
                                cropRatio = ratio,
                                zoom = zoom,
                                panX = panX,
                                panY = panY
                            ) { success, error ->
                                if (success) {
                                    result.success(true)
                                } else {
                                    result.error("CROP_ERROR", error ?: "Crop failed", null)
                                }
                            }
                        } else {
                            result.error("INVALID_ARGS", "Missing paths", null)
                        }
                    }
                    "createGif" -> {
                        val input = call.argument<String>("inputPath")
                        val output = call.argument<String>("outputPath")
                        val startMs = (call.argument<Number>("startMs"))?.toLong() ?: 0L
                        val endMs = (call.argument<Number>("endMs"))?.toLong() ?: 0L
                        val ratio = call.argument<String>("cropRatio") ?: "original"
                        val zoom = (call.argument<Number>("zoom"))?.toFloat() ?: 1.0f
                        val panX = (call.argument<Number>("panX"))?.toFloat() ?: 0.0f
                        val panY = (call.argument<Number>("panY"))?.toFloat() ?: 0.0f
                        val fps = call.argument<Int>("fps") ?: 10
                        val maxWidth = call.argument<Int>("maxWidth") ?: 420
                        if (input != null && output != null) {
                            VideoEditorHelper.createGif(
                                context = applicationContext,
                                inputPath = input,
                                outputPath = output,
                                startMs = startMs,
                                endMs = endMs,
                                cropRatio = ratio,
                                zoom = zoom,
                                panX = panX,
                                panY = panY,
                                fps = fps,
                                maxWidth = maxWidth
                            ) { success, error ->
                                if (success) {
                                    result.success(true)
                                } else {
                                    result.error("GIF_ERROR", error ?: "GIF creation failed", null)
                                }
                            }
                        } else {
                            result.error("INVALID_ARGS", "Missing paths", null)
                        }
                    }
                    "scanMediaFile" -> {
                        val path = call.argument<String>("path")
                        val mime = call.argument<String>("mimeType") ?: "*/*"
                        if (path != null) {
                            android.media.MediaScannerConnection.scanFile(
                                applicationContext,
                                arrayOf(path),
                                arrayOf(mime),
                                null
                            )
                            result.success(true)
                        } else {
                            result.error("INVALID_PATH", "Path is required", null)
                        }
                    }
                    "remuxTsToMp4" -> {
                        val input = call.argument<String>("inputPath")
                        val output = call.argument<String>("outputPath")
                        if (input != null && output != null) {
                            VideoEditorHelper.remuxTsToMp4(
                                context = applicationContext,
                                inputPath = input,
                                outputPath = output
                            ) { success, error ->
                                if (success) {
                                    result.success(true)
                                } else {
                                    result.error("REMUX_ERROR", error ?: "Remux failed", null)
                                }
                            }
                        } else {
                            result.error("INVALID_ARGS", "Missing inputPath or outputPath", null)
                        }
                    }
                    "nativeHttpGet" -> {
                        val urlStr = call.argument<String>("url")
                        val headers = call.argument<Map<String, String>>("headers")
                        if (urlStr != null) {
                            thread {
                                try {
                                    android.util.Log.d("AllDownNative", "nativeHttpGet start: $urlStr")
                                    val conn = openFollowRedirectsConnection(urlStr, headers)
                                    val code = conn.responseCode
                                    val inputStream = if (code in 200..299) conn.inputStream else conn.errorStream
                                    val text = inputStream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() } ?: ""

                                    val resHeaders = HashMap<String, String>()
                                    conn.headerFields.forEach { (k, vList) ->
                                        if (k != null && vList.isNotEmpty()) {
                                            resHeaders[k] = vList.joinToString(", ")
                                        }
                                    }

                                    android.util.Log.d("AllDownNative", "nativeHttpGet status: $code for $urlStr (error-code: ${resHeaders["X-Error-Code"]})")
                                    if (code !in 200..299) {
                                        android.util.Log.e("AllDownNative", "nativeHttpGet error response: headers=$resHeaders body=$text")
                                    }

                                    val resultMap = mapOf(
                                        "statusCode" to code,
                                        "body" to text,
                                        "headers" to resHeaders
                                    )
                                    runOnUiThread { result.success(resultMap) }
                                } catch (e: Exception) {
                                    android.util.Log.e("AllDownNative", "nativeHttpGet exception: ${e.message}", e)
                                    runOnUiThread { result.error("NATIVE_HTTP_ERROR", e.message, null) }
                                }
                            }
                        } else {
                            result.error("INVALID_ARGS", "URL is required", null)
                        }
                    }
                    "nativeDownloadFile" -> {
                        val urlStr = call.argument<String>("url")
                        val outputPath = call.argument<String>("outputPath")
                        val headers = call.argument<Map<String, String>>("headers")
                        val append = call.argument<Boolean>("append") ?: false
                        if (urlStr != null && outputPath != null) {
                            thread {
                                try {
                                    android.util.Log.d("AllDownNative", "nativeDownloadFile start: $urlStr -> $outputPath (append=$append)")
                                    val conn = openFollowRedirectsConnection(urlStr, headers)
                                    val code = conn.responseCode
                                    android.util.Log.d("AllDownNative", "nativeDownloadFile status: $code for $urlStr")
                                    if (code in 200..299) {
                                        val outFile = File(outputPath)
                                        outFile.parentFile?.mkdirs()
                                        var bytesWritten = 0L
                                        conn.inputStream.use { input ->
                                            FileOutputStream(outFile, append).use { output ->
                                                val buffer = ByteArray(32768)
                                                var read: Int
                                                while (input.read(buffer).also { read = it } != -1) {
                                                    output.write(buffer, 0, read)
                                                    bytesWritten += read
                                                }
                                                output.flush()
                                            }
                                        }
                                        runOnUiThread {
                                            result.success(mapOf("statusCode" to code, "bytesWritten" to bytesWritten))
                                        }
                                    } else {
                                        android.util.Log.e("AllDownNative", "nativeDownloadFile error HTTP_$code for $urlStr")
                                        runOnUiThread {
                                            result.error("HTTP_$code", "Download failed with HTTP $code", null)
                                        }
                                    }
                                } catch (e: Exception) {
                                    android.util.Log.e("AllDownNative", "nativeDownloadFile exception: ${e.message}", e)
                                    runOnUiThread { result.error("DOWNLOAD_ERROR", e.message, null) }
                                }
                            }
                        } else {
                            result.error("INVALID_ARGS", "Missing url or outputPath", null)
                        }
                    }
                    "webViewFetch" -> {
                        val urlStr = call.argument<String>("url")
                        if (urlStr != null) {
                            runOnUiThread {
                                try {
                                    android.util.Log.d("AllDownNative", "webViewFetch start: $urlStr")
                                    val wv = getOrCreateHeadlessWebView()
                                    val escapedUrl = JSONObject.quote(urlStr)
                                    var responded = false

                                    webBridge.setCallback { code, body ->
                                        if (!responded) {
                                            responded = true
                                            android.util.Log.d("AllDownNative", "webViewFetch bridge received: $code, length: ${body.length}")
                                            runOnUiThread {
                                                result.success(mapOf("statusCode" to code, "body" to body))
                                            }
                                        }
                                    }

                                    val handler = android.os.Handler(android.os.Looper.getMainLooper())
                                    handler.postDelayed({
                                        if (!responded) {
                                            responded = true
                                            android.util.Log.e("AllDownNative", "webViewFetch timeout for $urlStr")
                                            result.success(mapOf("statusCode" to 408, "body" to ""))
                                        }
                                    }, 15000)

                                    val js = """
                                        (function() {
                                            try {
                                                console.log("Fetching: " + $escapedUrl);
                                                fetch($escapedUrl, { mode: 'cors', credentials: 'omit' })
                                                    .then(function(r) {
                                                        console.log("Fetch response status: " + r.status);
                                                        return r.text().then(function(t) {
                                                            if (window.AllDownBridge) {
                                                                window.AllDownBridge.postResult(r.status, t);
                                                            } else {
                                                                console.error("AllDownBridge missing on window!");
                                                            }
                                                        });
                                                    })
                                                    .catch(function(e) {
                                                        console.error("Fetch catch: " + e);
                                                        if (window.AllDownBridge) {
                                                            window.AllDownBridge.postResult(500, e.toString());
                                                        }
                                                    });
                                            } catch(err) {
                                                console.error("JS error: " + err);
                                                if (window.AllDownBridge) {
                                                    window.AllDownBridge.postResult(500, err.toString());
                                                }
                                            }
                                        })();
                                    """.trimIndent()
                                    wv.evaluateJavascript(js, null)
                                } catch (e: Exception) {
                                    android.util.Log.e("AllDownNative", "webViewFetch error: ${e.message}", e)
                                    result.error("WEBVIEW_ERROR", e.message, null)
                                }
                            }
                        } else {
                            result.error("INVALID_ARGS", "URL is required", null)
                        }
                    }
                    "updateMediaNotification" -> {
                        syncActiveAudioSession()
                        val title = call.argument<String>("title") ?: "AllDown Audio"
                        val artist = call.argument<String>("artist") ?: ""
                        val isPlaying = call.argument<Boolean>("isPlaying") ?: false
                        val pos = (call.argument<Number>("positionMs"))?.toLong() ?: 0L
                        val dur = (call.argument<Number>("durationMs"))?.toLong() ?: 0L
                        val hasNext = call.argument<Boolean>("hasNext") ?: false
                        val hasPrev = call.argument<Boolean>("hasPrev") ?: false
                        mediaSessionManager?.updatePlaybackState(title, artist, isPlaying, pos, dur, hasNext, hasPrev)
                        AllDownMediaBrowserService.updatePlaybackState(title, artist, isPlaying, pos, dur)
                        result.success(true)
                    }
                    "stopMediaNotification" -> {
                        mediaSessionManager?.stopMedia()
                        result.success(true)
                    }
                    "getEqualizerParams" -> {
                        syncActiveAudioSession()
                        result.success(audioFxManager.getEqualizerParams())
                    }
                    "setEqualizerEnabled" -> {
                        syncActiveAudioSession()
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        result.success(audioFxManager.setEqualizerEnabled(enabled))
                    }
                    "setEqualizerBandLevel" -> {
                        syncActiveAudioSession()
                        val band = call.argument<Int>("band") ?: 0
                        val level = call.argument<Int>("level") ?: 0
                        result.success(audioFxManager.setBandLevel(band, level))
                    }
                    "useEqualizerPreset" -> {
                        syncActiveAudioSession()
                        val preset = call.argument<Int>("presetIndex") ?: 0
                        result.success(audioFxManager.usePreset(preset))
                    }
                    "setBassBoost" -> {
                        syncActiveAudioSession()
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        val strength = call.argument<Int>("strength") ?: 0
                        result.success(audioFxManager.setBassBoost(enabled, strength))
                    }
                    "setLoudness" -> {
                        syncActiveAudioSession()
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        val gainMb = call.argument<Int>("gainMb") ?: 0
                        result.success(audioFxManager.setLoudness(enabled, gainMb))
                    }
                    "pickExternalFolder" -> {
                        pendingFolderResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                            addFlags(
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                            )
                        }
                        try {
                            startActivityForResult(intent, REQUEST_CODE_PICK_FOLDER)
                        } catch (e: Exception) {
                            pendingFolderResult?.error("SAF_ERROR", e.message, null)
                            pendingFolderResult = null
                        }
                    }
                    "scanExternalFolder" -> {
                        val uriStr = call.argument<String>("uri")
                        if (!uriStr.isNullOrEmpty()) {
                            thread {
                                try {
                                    val uri = Uri.parse(uriStr)
                                    val files = ExternalFolderManager.scanAudioFiles(applicationContext, uri)
                                    runOnUiThread {
                                        result.success(files)
                                    }
                                } catch (e: Exception) {
                                    runOnUiThread {
                                        result.error("SCAN_ERROR", e.message, null)
                                    }
                                }
                            }
                        } else {
                            result.error("INVALID_URI", "Folder URI is required", null)
                        }
                    }
                    "releaseExternalFolder" -> {
                        val uriStr = call.argument<String>("uri")
                        if (!uriStr.isNullOrEmpty()) {
                            ExternalFolderManager.releaseUriPermission(applicationContext, Uri.parse(uriStr))
                            result.success(true)
                        } else {
                            result.success(false)
                        }
                    }
                    "deleteExternalFile" -> {
                        val uriStr = call.argument<String>("uri")
                        if (!uriStr.isNullOrEmpty()) {
                            val ok = ExternalFolderManager.deleteFile(applicationContext, Uri.parse(uriStr))
                            result.success(ok)
                        } else {
                            result.success(false)
                        }
                    }
                    "renameExternalFile" -> {
                        val uriStr = call.argument<String>("uri")
                        val newName = call.argument<String>("newName")
                        if (!uriStr.isNullOrEmpty() && !newName.isNullOrBlank()) {
                            val updatedUri = ExternalFolderManager.renameFile(applicationContext, Uri.parse(uriStr), newName)
                            result.success(updatedUri)
                        } else {
                            result.success(null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
        mediaSessionManager = MediaSessionManager(applicationContext, methodChannel)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_CODE_PICK_FOLDER) {
            if (resultCode == android.app.Activity.RESULT_OK && data?.data != null) {
                val treeUri = data.data!!
                try {
                    contentResolver.takePersistableUriPermission(
                        treeUri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                    )
                } catch (e: Exception) {
                    try {
                        contentResolver.takePersistableUriPermission(
                            treeUri,
                            Intent.FLAG_GRANT_READ_URI_PERMISSION
                        )
                    } catch (_: Exception) {}
                }
                val folderName = ExternalFolderManager.getFolderDisplayName(applicationContext, treeUri)
                pendingFolderResult?.success(mapOf("uri" to treeUri.toString(), "name" to folderName))
            } else {
                pendingFolderResult?.success(null)
            }
            pendingFolderResult = null
        }
    }

    override fun onDestroy() {
        mediaSessionManager?.release()
        audioFxManager.release()
        super.onDestroy()
    }

    private fun openFollowRedirectsConnection(
        initialUrl: String,
        headers: Map<String, String>?
    ): HttpURLConnection {
        var curUrl = initialUrl
        var redirects = 0
        while (redirects < 8) {
            val url = URL(curUrl)
            val conn = url.openConnection() as HttpURLConnection
            conn.instanceFollowRedirects = false
            conn.connectTimeout = 20000
            conn.readTimeout = 20000
            conn.setRequestProperty("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36")
            headers?.forEach { (k, v) -> conn.setRequestProperty(k, v) }
            val code = conn.responseCode
            if (code in 301..308 && code != 304) {
                val loc = conn.getHeaderField("Location")
                conn.disconnect()
                if (loc != null) {
                    curUrl = if (loc.startsWith("http://") || loc.startsWith("https://")) {
                        loc
                    } else {
                        URL(url, loc).toString()
                    }
                    redirects++
                    continue
                }
            }
            return conn
        }
        val conn = URL(curUrl).openConnection() as HttpURLConnection
        headers?.forEach { (k, v) -> conn.setRequestProperty(k, v) }
        return conn
    }

    private fun isWifiOrEthernetConnected(): Boolean {
        return try {
            val cm = applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val network = cm.activeNetwork ?: return false
            val capabilities = cm.getNetworkCapabilities(network) ?: return false
            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
        } catch (_: Exception) {
            true
        }
    }

    private fun openFileIntent(path: String) {
        try {
            val file = File(path)
            if (!file.exists()) return

            val authority = "${applicationContext.packageName}.fileprovider"
            val uri = FileProvider.getUriForFile(this, authority, file)
            val lower = path.lowercase()
            val mimeType = when {
                lower.endsWith(".mp3") || lower.endsWith(".m4a") || lower.endsWith(".wav") || lower.endsWith(".ogg") -> "audio/*"
                lower.endsWith(".gif") -> "image/gif"
                lower.endsWith(".jpg") || lower.endsWith(".jpeg") || lower.endsWith(".png") -> "image/*"
                else -> "video/*"
            }
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mimeType)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(intent)
        } catch (_: Exception) {}
    }

    private fun openFolderIntent(path: String) {
        try {
            val folder = File(path)
            val targetDir = if (folder.isDirectory) folder else folder.parentFile
            if (targetDir != null && targetDir.exists()) {
                val authority = "${applicationContext.packageName}.fileprovider"
                val uri = FileProvider.getUriForFile(this, authority, targetDir)
                val intent = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, "resource/folder")
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                if (intent.resolveActivityInfo(packageManager, 0) != null) {
                    startActivity(intent)
                    return
                }
            }
            val fallbackIntent = Intent(Intent.ACTION_VIEW).apply {
                type = "*/*"
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(fallbackIntent)
        } catch (_: Exception) {}
    }

    private fun installApkIntent(path: String): Boolean {
        return try {
            val file = File(path)
            if (!file.exists()) return false

            val authority = "${applicationContext.packageName}.fileprovider"
            val uri = FileProvider.getUriForFile(this, authority, file)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(intent)
            true
        } catch (e: Exception) {
            false
        }
    }
}
