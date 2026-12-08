package dev.khaled.kvideo

import android.app.ActivityManager
import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.PowerManager
import android.os.StatFs
import android.os.SystemClock
import android.telephony.TelephonyManager
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.DecoderReuseEvaluation
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.source.LoadEventInfo
import androidx.media3.exoplayer.source.MediaLoadData
import io.flutter.plugin.common.BinaryMessenger
import java.io.IOException

/**
 * Playback quality telemetry for one player: reads what ExoPlayer already
 * measures and forwards it to Dart as [QoeEvent]s and a per-play [QoeSummary].
 * Response headers are read from an allow-list only; URLs never leave.
 */
@UnstableApi
class QoeCollector(
    private val context: Context,
    binaryMessenger: BinaryMessenger,
    suffix: String,
) : AnalyticsListener, QoeApi {

    private val listener = QoeEventListener(binaryMessenger, suffix)
    private var player: ExoPlayer? = null

    private var playRequestedAt = 0L
    private var firstFrameAt = 0L
    private var seeking = false
    private var stallStartedAt = 0L
    private var stallCount = 0
    private var stallMs = 0L

    private var playingSince = 0L
    private var playMs = 0L
    private var bitrateTimeProduct = 0.0
    private var currentBitrate = 0
    private var formatChanges = 0

    private val bandwidths = mutableListOf<Long>()
    private val throughputs = mutableListOf<Long>()
    private var bytes = 0L
    private var cacheHits = 0
    private var cacheKnown = 0
    private var edgePop: String? = null

    private var droppedFrames = 0
    private var hardwareDecoder: Boolean? = null
    private var fatalErrors = 0
    private var nonFatalErrors = 0

    private var pending: QoeSummary? = null

    init {
        QoeApi.setUp(binaryMessenger, this, suffix)
    }

    fun attach(player: ExoPlayer) {
        this.player?.removeAnalyticsListener(this)
        this.player = player
        player.addAnalyticsListener(this)
    }

    fun playRequested() {
        if (pending == null && hasData()) pending = snapshot()
        reset()
        playRequestedAt = SystemClock.elapsedRealtime()
    }

    fun recovered(reason: String) {
        nonFatalErrors++
        emit(QoeEventType.RECOVERED, reason = reason)
    }

    fun release() {
        player?.removeAnalyticsListener(this)
        player = null
    }

    override fun takeSummary(): QoeSummary {
        pending?.let {
            pending = null
            return it
        }
        val summary = snapshot()
        reset()
        return summary
    }

    override fun deviceContext(): DeviceContext {
        var radio = "unknown"
        var linkDown: Long? = null
        var metered = false
        try {
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val caps = cm.getNetworkCapabilities(cm.activeNetwork)
            if (caps == null) {
                radio = "none"
            } else {
                radio = when {
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> cellularGeneration()
                    else -> "other"
                }
                linkDown = caps.linkDownstreamBandwidthKbps.toLong()
                metered = !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
            }
        } catch (_: Exception) {
        }

        val mccMnc = try {
            (context.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager)
                ?.networkOperator?.takeIf { it.length in 5..6 }
        } catch (_: Exception) {
            null
        }

        val power = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val thermal = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            power?.currentThermalStatus ?: 0
        } else 0

        val ramMb = try {
            val info = ActivityManager.MemoryInfo()
            (context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager).getMemoryInfo(info)
            info.totalMem / (1024 * 1024)
        } catch (_: Exception) {
            null
        }
        val freeDiskMb = try {
            StatFs(context.filesDir.path).availableBytes / (1024 * 1024)
        } catch (_: Exception) {
            null
        }

        return DeviceContext(
            radio = radio,
            mccMnc = mccMnc,
            linkDownKbps = linkDown,
            metered = metered,
            thermal = thermal.toLong(),
            lowPower = power?.isPowerSaveMode ?: false,
            ramMb = ramMb,
            freeDiskMb = freeDiskMb,
        )
    }

    private fun cellularGeneration(): String = try {
        val tm = context.getSystemService(Context.TELEPHONY_SERVICE) as TelephonyManager
        when (tm.dataNetworkType) {
            TelephonyManager.NETWORK_TYPE_NR -> "nr"
            TelephonyManager.NETWORK_TYPE_LTE -> "lte"
            TelephonyManager.NETWORK_TYPE_HSPAP, TelephonyManager.NETWORK_TYPE_HSPA,
            TelephonyManager.NETWORK_TYPE_HSDPA, TelephonyManager.NETWORK_TYPE_HSUPA,
            TelephonyManager.NETWORK_TYPE_UMTS -> "umts"
            TelephonyManager.NETWORK_TYPE_EDGE, TelephonyManager.NETWORK_TYPE_GPRS -> "gsm"
            else -> "cell"
        }
    } catch (_: SecurityException) {
        "cell"
    } catch (_: Exception) {
        "cell"
    }

    private fun isAd(): Boolean = player?.isPlayingAd ?: false

    private fun position(): Long = player?.currentPosition ?: 0L

    private fun bufferAhead(): Long = player?.totalBufferedDuration ?: 0L

    private fun emit(
        type: QoeEventType,
        bitrate: Long? = null,
        width: Long? = null,
        height: Long? = null,
        durationMs: Long? = null,
        httpStatus: Long? = null,
        resource: String? = null,
        reason: String? = null,
    ) {
        try {
            listener.onQoeEvent(
                QoeEvent(
                    type = type,
                    atMs = System.currentTimeMillis(),
                    positionMs = position(),
                    bitrate = bitrate,
                    width = width,
                    height = height,
                    bandwidth = bandwidths.lastOrNull(),
                    bufferMs = bufferAhead(),
                    durationMs = durationMs,
                    httpStatus = httpStatus,
                    resource = resource,
                    reason = reason,
                )
            ) {}
        } catch (_: Exception) {
        }
    }

    override fun onRenderedFirstFrame(
        eventTime: AnalyticsListener.EventTime, output: Any, renderTimeMs: Long
    ) {
        if (firstFrameAt != 0L || isAd()) return
        firstFrameAt = SystemClock.elapsedRealtime()
        val join = if (playRequestedAt > 0) firstFrameAt - playRequestedAt else null
        emit(QoeEventType.FIRST_FRAME, bitrate = currentBitrate.toLong(), durationMs = join)
    }

    override fun onPositionDiscontinuity(
        eventTime: AnalyticsListener.EventTime,
        oldPosition: Player.PositionInfo,
        newPosition: Player.PositionInfo,
        reason: Int,
    ) {
        if (reason == Player.DISCONTINUITY_REASON_SEEK) seeking = true
    }

    override fun onPlaybackStateChanged(eventTime: AnalyticsListener.EventTime, state: Int) {
        val now = SystemClock.elapsedRealtime()
        when (state) {
            Player.STATE_BUFFERING -> {
                if (firstFrameAt == 0L || seeking || isAd() || stallStartedAt != 0L) return
                stallStartedAt = now
                emit(QoeEventType.STALL_START)
            }

            Player.STATE_READY, Player.STATE_ENDED, Player.STATE_IDLE -> {
                seeking = false
                if (stallStartedAt == 0L) return
                val duration = now - stallStartedAt
                stallStartedAt = 0L
                stallCount++
                stallMs += duration
                emit(QoeEventType.STALL_END, durationMs = duration, reason = "rebuffer")
            }
        }
    }

    override fun onIsPlayingChanged(eventTime: AnalyticsListener.EventTime, isPlaying: Boolean) {
        val now = SystemClock.elapsedRealtime()
        if (isPlaying && !isAd()) {
            playingSince = now
        } else {
            accruePlay(now)
            playingSince = 0L
        }
    }

    private fun accruePlay(now: Long) {
        if (playingSince == 0L) return
        val delta = now - playingSince
        playMs += delta
        bitrateTimeProduct += currentBitrate.toDouble() * delta
        playingSince = now
    }

    override fun onVideoInputFormatChanged(
        eventTime: AnalyticsListener.EventTime,
        format: Format,
        decoderReuseEvaluation: DecoderReuseEvaluation?,
    ) {
        if (isAd()) return
        accruePlay(SystemClock.elapsedRealtime())
        val bitrate = when {
            format.bitrate != Format.NO_VALUE -> format.bitrate
            format.averageBitrate != Format.NO_VALUE -> format.averageBitrate
            format.peakBitrate != Format.NO_VALUE -> format.peakBitrate
            else -> 0
        }
        if (currentBitrate != 0 && bitrate != currentBitrate) formatChanges++
        currentBitrate = bitrate
        emit(
            QoeEventType.VARIANT_CHANGE,
            bitrate = bitrate.toLong(),
            width = format.width.takeIf { it != Format.NO_VALUE }?.toLong(),
            height = format.height.takeIf { it != Format.NO_VALUE }?.toLong(),
        )
    }

    override fun onBandwidthEstimate(
        eventTime: AnalyticsListener.EventTime,
        totalLoadTimeMs: Int,
        totalBytesLoaded: Long,
        bitrateEstimate: Long,
    ) {
        if (bitrateEstimate > 0 && bandwidths.size < 5000) bandwidths.add(bitrateEstimate)
    }

    override fun onLoadCompleted(
        eventTime: AnalyticsListener.EventTime,
        loadEventInfo: LoadEventInfo,
        mediaLoadData: MediaLoadData,
    ) {
        if (mediaLoadData.dataType != C.DATA_TYPE_MEDIA || isAd()) return
        bytes += loadEventInfo.bytesLoaded
        if (loadEventInfo.loadDurationMs > 0 && loadEventInfo.bytesLoaded > 0 && throughputs.size < 5000) {
            throughputs.add(loadEventInfo.bytesLoaded * 8 / loadEventInfo.loadDurationMs)
        }
        readCdnHeaders(loadEventInfo.responseHeaders)
    }

    private fun header(headers: Map<String, List<String>>, name: String): String? =
        headers.entries.firstOrNull { it.key.equals(name, ignoreCase = true) }?.value?.firstOrNull()

    private fun readCdnHeaders(headers: Map<String, List<String>>) {
        val status = header(headers, "cf-cache-status")
            ?: header(headers, "x-cache-status")
            ?: header(headers, "x-cache")
        if (status != null) {
            cacheKnown++
            if (status.contains("HIT", ignoreCase = true)) cacheHits++
        }
        if (edgePop == null) {
            edgePop = header(headers, "x-amz-cf-pop")?.take(12)
                ?: header(headers, "cf-ray")?.substringAfterLast('-', "")?.takeIf { it.isNotEmpty() }?.take(12)
        }
    }

    override fun onLoadError(
        eventTime: AnalyticsListener.EventTime,
        loadEventInfo: LoadEventInfo,
        mediaLoadData: MediaLoadData,
        error: IOException,
        wasCanceled: Boolean,
    ) {
        if (wasCanceled) return
        nonFatalErrors++
        val status = (error as? HttpDataSource.InvalidResponseCodeException)?.responseCode
        val resource = when (mediaLoadData.dataType) {
            C.DATA_TYPE_MANIFEST -> "manifest"
            C.DATA_TYPE_MEDIA -> "segment"
            C.DATA_TYPE_DRM -> "key"
            C.DATA_TYPE_MEDIA_INITIALIZATION -> "init"
            else -> "other"
        }
        emit(
            QoeEventType.LOAD_ERROR,
            httpStatus = status?.toLong(),
            resource = resource,
            reason = error.javaClass.simpleName.take(60),
        )
    }

    override fun onPlayerError(eventTime: AnalyticsListener.EventTime, error: PlaybackException) {
        fatalErrors++
    }

    override fun onVideoDecoderInitialized(
        eventTime: AnalyticsListener.EventTime,
        decoderName: String,
        initializedTimestampMs: Long,
        initializationDurationMs: Long,
    ) {
        if (isAd()) return
        hardwareDecoder = !(decoderName.startsWith("OMX.google.") || decoderName.startsWith("c2.android."))
    }

    override fun onDroppedVideoFrames(
        eventTime: AnalyticsListener.EventTime, droppedFrames: Int, elapsedMs: Long
    ) {
        this.droppedFrames += droppedFrames
    }

    private fun hasData(): Boolean = firstFrameAt != 0L || playMs > 0 || bytes > 0

    private fun percentile(values: List<Long>, p: Double): Long? {
        if (values.isEmpty()) return null
        val sorted = values.sorted()
        return sorted[((sorted.size - 1) * p).toInt()]
    }

    private fun snapshot(): QoeSummary {
        val now = SystemClock.elapsedRealtime()
        accruePlay(now)
        if (stallStartedAt != 0L) {
            stallCount++
            stallMs += now - stallStartedAt
            stallStartedAt = now
        }
        return QoeSummary(
            source = "media3",
            joinTimeMs = if (firstFrameAt > 0 && playRequestedAt > 0) firstFrameAt - playRequestedAt else null,
            playMs = playMs,
            stallCount = stallCount.toLong(),
            stallMs = stallMs,
            meanBitrate = if (playMs > 0) (bitrateTimeProduct / playMs).toLong() else currentBitrate.toLong().takeIf { it > 0 },
            meanBandwidth = if (bandwidths.isEmpty()) null else bandwidths.average().toLong(),
            formatChanges = formatChanges.toLong(),
            throughputP10 = percentile(throughputs, 0.10),
            throughputP50 = percentile(throughputs, 0.50),
            ttfbP50Ms = null,
            bytes = bytes,
            droppedFrames = droppedFrames.toLong(),
            hardwareDecoder = hardwareDecoder,
            cacheHitPerMille = if (cacheKnown > 0) (cacheHits * 1000L / cacheKnown) else null,
            edgePop = edgePop,
            fatalErrors = fatalErrors.toLong(),
            nonFatalErrors = nonFatalErrors.toLong(),
        )
    }

    private fun reset() {
        playRequestedAt = 0L
        firstFrameAt = 0L
        seeking = false
        stallStartedAt = 0L
        stallCount = 0
        stallMs = 0L
        playingSince = if (player?.isPlaying == true && !isAd()) SystemClock.elapsedRealtime() else 0L
        playMs = 0L
        bitrateTimeProduct = 0.0
        formatChanges = 0
        bandwidths.clear()
        throughputs.clear()
        bytes = 0L
        cacheHits = 0
        cacheKnown = 0
        edgePop = null
        droppedFrames = 0
        hardwareDecoder = null
        fatalErrors = 0
        nonFatalErrors = 0
    }
}
