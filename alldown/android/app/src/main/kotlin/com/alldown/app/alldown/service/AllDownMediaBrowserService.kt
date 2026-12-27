package com.alldown.app.alldown.service

import android.content.Context
import android.media.MediaPlayer
import android.os.Bundle
import android.support.v4.media.MediaBrowserCompat
import android.support.v4.media.MediaDescriptionCompat
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import androidx.media.MediaBrowserServiceCompat
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import java.io.File

class AllDownMediaBrowserService : MediaBrowserServiceCompat() {

    private var mediaSession: MediaSessionCompat? = null
    private var fallbackPlayer: MediaPlayer? = null

    override fun onCreate() {
        super.onCreate()
        INSTANCE = this

        mediaSession = MediaSessionCompat(this, "AllDownAutoSession").apply {
            setFlags(
                MediaSessionCompat.FLAG_HANDLES_MEDIA_BUTTONS or
                    MediaSessionCompat.FLAG_HANDLES_TRANSPORT_CONTROLS
            )
            setCallback(mediaSessionCallback)
            isActive = true
        }

        sessionToken = mediaSession?.sessionToken
    }

    override fun onDestroy() {
        try {
            fallbackPlayer?.release()
        } catch (_: Exception) {}
        fallbackPlayer = null
        mediaSession?.release()
        mediaSession = null
        if (INSTANCE === this) INSTANCE = null
        super.onDestroy()
    }

    private val mediaSessionCallback = object : MediaSessionCompat.Callback() {

        override fun onPlay() {
            if (MediaBridge.channel != null) {
                MediaBridge.channel?.invokeMethod("onMediaPlay", null)
            } else {
                fallbackPlayer?.start()
                updateFallbackPlaybackState(true)
            }
        }

        override fun onPause() {
            if (MediaBridge.channel != null) {
                MediaBridge.channel?.invokeMethod("onMediaPause", null)
            } else {
                fallbackPlayer?.pause()
                updateFallbackPlaybackState(false)
            }
        }

        override fun onSkipToNext() {
            MediaBridge.channel?.invokeMethod("onMediaSkipNext", null)
        }

        override fun onSkipToPrevious() {
            MediaBridge.channel?.invokeMethod("onMediaSkipPrevious", null)
        }

        override fun onSeekTo(pos: Long) {
            if (MediaBridge.channel != null) {
                MediaBridge.channel?.invokeMethod("onMediaSeekTo", pos)
            } else {
                try {
                    fallbackPlayer?.seekTo(pos.toInt())
                    updateFallbackPlaybackState(fallbackPlayer?.isPlaying == true)
                } catch (_: Exception) {}
            }
        }

        override fun onStop() {
            if (MediaBridge.channel != null) {
                MediaBridge.channel?.invokeMethod("onMediaStop", null)
            } else {
                try {
                    fallbackPlayer?.stop()
                } catch (_: Exception) {}
                updateFallbackPlaybackState(false)
            }
        }

        override fun onPlayFromMediaId(mediaId: String?, extras: Bundle?) {
            if (mediaId.isNullOrEmpty()) return
            if (MediaBridge.channel != null) {
                MediaBridge.channel?.invokeMethod("onMediaPlayId", mediaId)
            } else {
                playLocalFileFallback(mediaId)
            }
        }
    }

    private fun playLocalFileFallback(mediaId: String) {
        val path = resolvePathFromLibrary(mediaId) ?: mediaId
        if (!File(path).exists()) return
        try {
            fallbackPlayer?.release()
            fallbackPlayer = MediaPlayer().apply {
                setDataSource(path)
                prepare()
                start()
            }
            val title = File(path).nameWithoutExtension
            val duration = fallbackPlayer?.duration?.toLong() ?: 0L
            updateSessionState(title, "AllDown", true, 0L, duration)
        } catch (_: Exception) {
            val errState = PlaybackStateCompat.Builder()
                .setState(PlaybackStateCompat.STATE_ERROR, 0L, 0f)
                .build()
            mediaSession?.setPlaybackState(errState)
        }
    }

    private fun updateFallbackPlaybackState(isPlaying: Boolean) {
        val player = fallbackPlayer ?: return
        val pos = try { player.currentPosition.toLong() } catch (_: Exception) { 0L }
        val state = if (isPlaying) PlaybackStateCompat.STATE_PLAYING else PlaybackStateCompat.STATE_PAUSED
        val pbState = PlaybackStateCompat.Builder()
            .setActions(
                PlaybackStateCompat.ACTION_PLAY or
                    PlaybackStateCompat.ACTION_PAUSE or
                    PlaybackStateCompat.ACTION_PLAY_PAUSE or
                    PlaybackStateCompat.ACTION_SKIP_TO_NEXT or
                    PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS or
                    PlaybackStateCompat.ACTION_SEEK_TO or
                    PlaybackStateCompat.ACTION_STOP
            )
            .setState(state, pos, 1.0f)
            .build()
        mediaSession?.setPlaybackState(pbState)
    }

    private fun updateSessionState(
        title: String,
        artist: String,
        isPlaying: Boolean,
        positionMs: Long,
        durationMs: Long
    ) {
        val state = if (isPlaying) PlaybackStateCompat.STATE_PLAYING else PlaybackStateCompat.STATE_PAUSED
        val pbState = PlaybackStateCompat.Builder()
            .setActions(
                PlaybackStateCompat.ACTION_PLAY or
                    PlaybackStateCompat.ACTION_PAUSE or
                    PlaybackStateCompat.ACTION_PLAY_PAUSE or
                    PlaybackStateCompat.ACTION_SKIP_TO_NEXT or
                    PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS or
                    PlaybackStateCompat.ACTION_SEEK_TO or
                    PlaybackStateCompat.ACTION_STOP
            )
            .setState(state, positionMs, if (isPlaying) 1.0f else 0f)
            .build()

        val metadata = MediaMetadataCompat.Builder()
            .putString(MediaMetadataCompat.METADATA_KEY_TITLE, title)
            .putString(MediaMetadataCompat.METADATA_KEY_ARTIST, artist)
            .putLong(MediaMetadataCompat.METADATA_KEY_DURATION, durationMs)
            .build()

        mediaSession?.setMetadata(metadata)
        mediaSession?.setPlaybackState(pbState)
    }

    override fun onGetRoot(
        clientPackageName: String,
        clientUid: Int,
        rootHints: Bundle?
    ): BrowserRoot {
        return BrowserRoot(ROOT_ID, null)
    }

    override fun onLoadChildren(
        parentId: String,
        result: Result<MutableList<MediaBrowserCompat.MediaItem>>
    ) {
        val children = when (parentId) {
            ROOT_ID -> mutableListOf(
                browsableItem("all_audio", "All Audio", "Downloaded & external tracks"),
                browsableItem("favorites", "Favorites", "Starred audio tracks"),
                browsableItem("most_played", "Most Played", "Top played in AllDown")
            )
            else -> loadMediaLibrary(parentId)
        }
        result.sendResult(children)
    }

    private fun browsableItem(id: String, title: String, subtitle: String): MediaBrowserCompat.MediaItem {
        val desc = MediaDescriptionCompat.Builder()
            .setMediaId(id)
            .setTitle(title)
            .setSubtitle(subtitle)
            .build()
        return MediaBrowserCompat.MediaItem(desc, MediaBrowserCompat.MediaItem.FLAG_BROWSABLE)
    }

    private fun resolvePathFromLibrary(mediaId: String): String? {
        val prefs = getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        val json = prefs.getString("flutter.alldown_library_v2", null) ?: return null
        return try {
            val array = JSONArray(json)
            for (i in 0 until array.length()) {
                val obj = array.getJSONObject(i)
                if (obj.optString("id") == mediaId || obj.optString("localPath") == mediaId) {
                    return obj.optString("localPath")
                }
            }
            null
        } catch (_: Exception) {
            null
        }
    }

    private fun loadMediaLibrary(category: String): MutableList<MediaBrowserCompat.MediaItem> {
        val items = mutableListOf<MediaBrowserCompat.MediaItem>()
        val prefs = getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        val json = prefs.getString("flutter.alldown_library_v2", null) ?: return items
        val favRaw = prefs.getString("flutter.alldown_favorite_ids_v1", null)
        val favSet = mutableSetOf<String>()
        if (favRaw != null) {
            try {
                val favArr = JSONArray(favRaw)
                for (i in 0 until favArr.length()) {
                    favSet.add(favArr.optString(i))
                }
            } catch (_: Exception) {}
        }

        try {
            val array = JSONArray(json)
            val rows = mutableListOf<org.json.JSONObject>()
            for (i in 0 until array.length()) {
                val item = array.getJSONObject(i)
                if (!item.optBoolean("isAudio", false)) continue
                val id = item.optString("id")
                val isFav = item.optBoolean("isFavorite", false) || favSet.contains(id)
                if (category == "favorites" && !isFav) continue
                rows.add(item)
            }

            if (category == "most_played") {
                rows.sortByDescending { it.optInt("playCount", 0) }
            }

            for (item in rows) {
                val mediaId = item.optString("id").ifEmpty { item.optString("localPath") }
                if (mediaId.isEmpty()) continue
                val desc = MediaDescriptionCompat.Builder()
                    .setMediaId(mediaId)
                    .setTitle(item.optString("title", "AllDown Audio"))
                    .setSubtitle(item.optString("channel", "AllDown"))
                    .build()
                items.add(MediaBrowserCompat.MediaItem(desc, MediaBrowserCompat.MediaItem.FLAG_PLAYABLE))
            }
        } catch (_: Exception) {}

        return items
    }

    companion object MediaBridge {
        private const val ROOT_ID = "root"
        var channel: MethodChannel? = null
        private var INSTANCE: AllDownMediaBrowserService? = null

        fun updatePlaybackState(
            title: String,
            artist: String,
            isPlaying: Boolean,
            positionMs: Long,
            durationMs: Long
        ) {
            INSTANCE?.updateSessionState(title, artist, isPlaying, positionMs, durationMs)
        }
    }
}
