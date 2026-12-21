package ren.onekb.openuu

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaRecorder
import android.media.projection.MediaProjection
import android.os.Build
import android.os.Process
import android.util.Log
import androidx.core.content.ContextCompat
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.abs
import kotlin.math.tanh

/**
 * Captures Android 10+ (`API 29+`) internal playback audio and encodes 48 kHz stereo raw AAC-LC
 * frames (`codec = 3`) for OpenUU clients.
 *
 * Supports two capture backends:
 * 1. **Basic Full-screen Mode** (`mediaProjection != null`): uses [AudioPlaybackCaptureConfiguration]
 *    with `RECORD_AUDIO` permission.
 * 2. **Enhanced Multi-Window Mode** (`privilegedRemoteSubmix = true`, running in `OpenUUPrivServer`
 *    under `UID 2000 com.android.shell` / `UID 0 root`): uses `MediaRecorder.AudioSource.REMOTE_SUBMIX`
 *    via `CAPTURE_AUDIO_OUTPUT` without requiring a `MediaProjection` consent dialog.
 *
 * Audio quality safeguards:
 * - Prefers `ENCODING_PCM_FLOAT` capture with gentle soft-limiting (`-0.5 dB` headroom) before
 *   converting to 16-bit PCM, preventing hard-clipping harmonics on loud 0 dBFS music and
 *   44.1 kHz -> 48 kHz resampled streams (with automatic fallback to `ENCODING_PCM_16BIT`).
 * - Encodes at 192 kbps AAC-LC with SBR explicitly disabled and drains output buffers before
 *   retrying `dequeueInputBuffer` so continuous music frames are never silently dropped.
 */
class SystemAudioEncoder private constructor(
    private val context: Context,
    private val mediaProjection: MediaProjection?,
    private val privilegedRemoteSubmix: Boolean,
    private val onEncodedAudio: (
        codec: Int,
        flags: Int,
        channels: Int,
        sampleRate: Int,
        timestampUs: Long,
        data: ByteArray
    ) -> Unit,
    private val onStateChanged: (active: Boolean) -> Unit,
    private val onLog: (String) -> Unit
) {
    constructor(
        context: Context,
        mediaProjection: MediaProjection,
        onEncodedAudio: (
            codec: Int,
            flags: Int,
            channels: Int,
            sampleRate: Int,
            timestampUs: Long,
            data: ByteArray
        ) -> Unit
    ) : this(
        context = context,
        mediaProjection = mediaProjection,
        privilegedRemoteSubmix = false,
        onEncodedAudio = onEncodedAudio,
        onStateChanged = {},
        onLog = { msg -> Log.i(TAG, msg) }
    )

    companion object {
        private const val TAG = "OpenUUHostAudio"
        const val CODEC_AAC_LC = 3
        private const val SAMPLE_RATE = 48_000
        private const val CHANNELS = 2
        private const val BITRATE = 192_000
        private const val AAC_FRAME_SAMPLES = 1024
        private const val PCM16_FRAME_BYTES = AAC_FRAME_SAMPLES * CHANNELS * 2 // 4096 bytes (~21.33ms)
        private const val SILENCE_THRESHOLD_PCM16 = 2
        private const val SILENCE_GATE_STREAK = 8
        private const val HEADROOM_SCALE = 0.944f // ~-0.5 dB headroom before soft limiter

        /**
         * Creates an encoder for `OpenUUPrivServer` (`UID 2000 shell` / `UID 0 root`) using
         * `MediaRecorder.AudioSource.REMOTE_SUBMIX` without needing `MediaProjection`.
         */
        fun forPrivilegedSubmix(
            context: Context,
            onEncodedAudio: (
                codec: Int,
                flags: Int,
                channels: Int,
                sampleRate: Int,
                timestampUs: Long,
                data: ByteArray
            ) -> Unit,
            onStateChanged: (active: Boolean) -> Unit = {},
            onLog: (String) -> Unit = { msg -> Log.i(TAG, msg) }
        ): SystemAudioEncoder = SystemAudioEncoder(
            context = context,
            mediaProjection = null,
            privilegedRemoteSubmix = true,
            onEncodedAudio = onEncodedAudio,
            onStateChanged = onStateChanged,
            onLog = onLog
        )

        /**
         * Converts normalized float PCM samples to 16-bit signed little-endian PCM with a gentle
         * soft-limiting knee above 0.90 to avoid harsh high-frequency clipping artifacts on loud
         * music transients, returning the peak absolute PCM16 sample in the frame.
         */
        internal fun floatToPcm16LeWithSoftLimit(
            src: FloatArray,
            sampleCount: Int,
            dstBytes: ByteArray,
            dstByteOffset: Int
        ): Int {
            var peak = 0
            var outIdx = dstByteOffset
            for (i in 0 until sampleCount) {
                var x = src[i] * HEADROOM_SCALE
                if (x > 0.90f) {
                    x = 0.90f + 0.10f * tanh(((x - 0.90f) / 0.10f).toDouble()).toFloat()
                } else if (x < -0.90f) {
                    x = -0.90f + 0.10f * tanh(((x + 0.90f) / 0.10f).toDouble()).toFloat()
                }
                val clamped = x.coerceIn(-1.0f, 1.0f)
                val s = (clamped * 32767.0f).toInt().coerceIn(-32768, 32767)
                val a = if (s == -32768) 32768 else abs(s)
                if (a > peak) peak = a
                dstBytes[outIdx] = (s and 0xFF).toByte()
                dstBytes[outIdx + 1] = ((s ushr 8) and 0xFF).toByte()
                outIdx += 2
            }
            return peak
        }

        internal fun computePcm16LePeak(pcmBytes: ByteArray, byteLength: Int): Int {
            var peak = 0
            var i = 0
            val limit = byteLength - 1
            while (i < limit) {
                val lo = pcmBytes[i].toInt() and 0xFF
                val hi = pcmBytes[i + 1].toInt()
                val s = (hi shl 8) or lo
                val a = if (s == -32768) 32768 else abs(s)
                if (a > peak) peak = a
                i += 2
            }
            return peak
        }
    }

    private val running = AtomicBoolean(false)
    private var workerThread: Thread? = null
    private var didMuteSpeaker = false

    val isActive: Boolean get() = running.get()

    fun start(muteHostSpeaker: Boolean): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        if (!privilegedRemoteSubmix) {
            if (mediaProjection == null) return false
            val hasPerm = ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.RECORD_AUDIO
            ) == PackageManager.PERMISSION_GRANTED
            if (!hasPerm) {
                onLog("RECORD_AUDIO not granted; skipping internal audio capture")
                return false
            }
        }
        if (!running.compareAndSet(false, true)) return true

        if (!privilegedRemoteSubmix) {
            applyHostSpeakerMute(muteHostSpeaker)
        }
        onStateChanged(true)
        workerThread = Thread(::captureAndEncodeLoop, "OpenUUHostAudioEnc").apply {
            isDaemon = true
            start()
        }
        return true
    }

    fun updateMuteHost(muteHostSpeaker: Boolean) {
        if (!running.get() || privilegedRemoteSubmix) return
        applyHostSpeakerMute(muteHostSpeaker)
    }

    fun stop() {
        if (!running.compareAndSet(true, false)) {
            restoreSpeakerIfMuted()
            return
        }
        val wt = workerThread
        workerThread = null
        if (wt != null && wt !== Thread.currentThread()) {
            wt.interrupt()
            runCatching { wt.join(600L) }
        }
        restoreSpeakerIfMuted()
        onStateChanged(false)
    }

    private fun applyHostSpeakerMute(shouldMute: Boolean) {
        val am = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        runCatching {
            if (shouldMute && !didMuteSpeaker) {
                am.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_MUTE, 0)
                didMuteSpeaker = true
            } else if (!shouldMute && didMuteSpeaker) {
                am.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_UNMUTE, 0)
                didMuteSpeaker = false
            }
        }
    }

    private fun restoreSpeakerIfMuted() {
        if (!didMuteSpeaker) return
        didMuteSpeaker = false
        val am = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        runCatching {
            am.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_UNMUTE, 0)
        }
    }

    private data class BuiltAudioRecord(
        val record: AudioRecord,
        val isFloatPcm: Boolean
    )

    @SuppressLint("MissingPermission", "PrivateApi", "DiscouragedPrivateApi")
    private fun buildAudioRecord(): BuiltAudioRecord? {
        // Prefer ENCODING_PCM_FLOAT (32-bit float) to avoid 16-bit hard-clipping during
        // AudioFlinger 44.1 kHz -> 48 kHz resampling or loud music peaks; fall back to PCM_16BIT.
        val encodings = intArrayOf(AudioFormat.ENCODING_PCM_FLOAT, AudioFormat.ENCODING_PCM_16BIT)
        var lastErr: Throwable? = null

        for (encoding in encodings) {
            val isFloat = encoding == AudioFormat.ENCODING_PCM_FLOAT
            val bytesPerFrame = CHANNELS * (if (isFloat) 4 else 2)
            val minBuf = AudioRecord.getMinBufferSize(
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_STEREO,
                encoding
            )
            if (minBuf <= 0) continue

            val bufSize = (minBuf * 3).coerceAtLeast(AAC_FRAME_SAMPLES * bytesPerFrame * 4)
            val audioFmt = AudioFormat.Builder()
                .setEncoding(encoding)
                .setSampleRate(SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_IN_STEREO)
                .build()

            try {
                val builder = AudioRecord.Builder()
                    .setAudioFormat(audioFmt)
                    .setBufferSizeInBytes(bufSize)

                if (privilegedRemoteSubmix) {
                    val attrsBuilder = AudioAttributes.Builder()
                    // Hidden @SystemApi AudioAttributes.Builder.setInternalCapturePreset(int)
                    val setPreset = AudioAttributes.Builder::class.java.getMethod(
                        "setInternalCapturePreset",
                        Int::class.javaPrimitiveType
                    )
                    setPreset.invoke(attrsBuilder, MediaRecorder.AudioSource.REMOTE_SUBMIX)
                    val attrs = attrsBuilder.build()

                    val setAudioAttrs = AudioRecord.Builder::class.java.getMethod(
                        "setAudioAttributes",
                        AudioAttributes::class.java
                    )
                    setAudioAttrs.invoke(builder, attrs)

                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        // Android 12+ requires a Context with valid AttributionSource (com.android.shell)
                        runCatching {
                            val setCtx = AudioRecord.Builder::class.java.getMethod(
                                "setContext",
                                Context::class.java
                            )
                            setCtx.invoke(builder, context)
                        }
                    }
                } else {
                    val mp = mediaProjection ?: return null
                    val captureCfg = AudioPlaybackCaptureConfiguration.Builder(mp)
                        .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                        .addMatchingUsage(AudioAttributes.USAGE_GAME)
                        .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                        .build()
                    builder.setAudioPlaybackCaptureConfig(captureCfg)
                }

                val rec = builder.build()
                if (rec.state == AudioRecord.STATE_INITIALIZED) {
                    onLog(
                        "AudioRecord ready mode=${if (privilegedRemoteSubmix) "priv_submix" else "projection"} " +
                            "pcm=${if (isFloat) "float32" else "pcm16"} sr=$SAMPLE_RATE ch=$CHANNELS buf=$bufSize"
                    )
                    return BuiltAudioRecord(rec, isFloat)
                } else {
                    runCatching { rec.release() }
                }
            } catch (t: Throwable) {
                lastErr = t
            }
        }

        if (lastErr != null) {
            onLog("AudioRecord init failed (${if (privilegedRemoteSubmix) "priv_submix" else "projection"}): ${lastErr.message}")
        }
        return null
    }

    @SuppressLint("MissingPermission")
    private fun captureAndEncodeLoop() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        runCatching { Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO) }

        var record: AudioRecord? = null
        var codec: MediaCodec? = null

        try {
            val built = buildAudioRecord()
            if (built == null) {
                running.set(false)
                onStateChanged(false)
                return
            }
            record = built.record
            val isFloatPcm = built.isFloatPcm

            val fmt = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, SAMPLE_RATE, CHANNELS).apply {
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                setInteger(MediaFormat.KEY_BIT_RATE, BITRATE)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16_384)
                setInteger(MediaFormat.KEY_PCM_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
                setInteger(MediaFormat.KEY_AAC_SBR_MODE, 0)
            }
            codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            codec.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            codec.start()
            record.startRecording()

            val floatBuf = if (isFloatPcm) FloatArray(AAC_FRAME_SAMPLES * CHANNELS) else null
            val pcmFrameBuf = ByteArray(PCM16_FRAME_BYTES)
            val info = MediaCodec.BufferInfo()
            var totalSamples = 0L
            var silentFrameStreak = 0
            var activeOutSampleRate = SAMPLE_RATE
            var activeOutChannels = CHANNELS

            while (running.get() && !Thread.currentThread().isInterrupted) {
                val framePeak: Int
                if (isFloatPcm && floatBuf != null) {
                    val targetFloats = floatBuf.size
                    var filled = 0
                    while (filled < targetFloats && running.get() && !Thread.currentThread().isInterrupted) {
                        val n = record.read(
                            floatBuf,
                            filled,
                            targetFloats - filled,
                            AudioRecord.READ_BLOCKING
                        )
                        if (n <= 0) {
                            if (n < 0) throw IllegalStateException("AudioRecord.read(float) returned $n")
                            break
                        }
                        filled += n
                    }
                    if (filled < targetFloats) continue
                    framePeak = floatToPcm16LeWithSoftLimit(floatBuf, targetFloats, pcmFrameBuf, 0)
                } else {
                    var filled = 0
                    while (filled < PCM16_FRAME_BYTES && running.get() && !Thread.currentThread().isInterrupted) {
                        val n = record.read(pcmFrameBuf, filled, PCM16_FRAME_BYTES - filled)
                        if (n <= 0) {
                            if (n < 0) throw IllegalStateException("AudioRecord.read(pcm16) returned $n")
                            break
                        }
                        filled += n
                    }
                    if (filled < PCM16_FRAME_BYTES) continue
                    framePeak = computePcm16LePeak(pcmFrameBuf, PCM16_FRAME_BYTES)
                }

                val ptsUs = (totalSamples * 1_000_000L) / SAMPLE_RATE
                totalSamples += AAC_FRAME_SAMPLES

                if (framePeak <= SILENCE_THRESHOLD_PCM16) {
                    silentFrameStreak++
                    if (silentFrameStreak > SILENCE_GATE_STREAK) {
                        // Drain any lingering encoder output and skip encoding pure digital silence
                        val (sr, ch) = drainEncoderOutputs(codec, info, activeOutSampleRate, activeOutChannels)
                        activeOutSampleRate = sr
                        activeOutChannels = ch
                        continue
                    }
                } else {
                    silentFrameStreak = 0
                }

                // Feed the complete 1024-frame PCM16 chunk into MediaCodec, draining outputs first
                // if the encoder input queue is momentarily full so music frames are never dropped.
                var queued = false
                for (attempt in 0 until 6) {
                    val inIdx = codec.dequeueInputBuffer(10_000L)
                    if (inIdx >= 0) {
                        val inBuf = codec.getInputBuffer(inIdx)
                        if (inBuf != null) {
                            inBuf.clear()
                            val toCopy = PCM16_FRAME_BYTES.coerceAtMost(inBuf.remaining())
                            inBuf.put(pcmFrameBuf, 0, toCopy)
                            codec.queueInputBuffer(inIdx, 0, toCopy, ptsUs, 0)
                        } else {
                            codec.queueInputBuffer(inIdx, 0, 0, 0L, 0)
                        }
                        queued = true
                        break
                    }
                    val (sr, ch) = drainEncoderOutputs(codec, info, activeOutSampleRate, activeOutChannels)
                    activeOutSampleRate = sr
                    activeOutChannels = ch
                    if (!running.get() || Thread.currentThread().isInterrupted) break
                }

                if (queued) {
                    val (sr, ch) = drainEncoderOutputs(codec, info, activeOutSampleRate, activeOutChannels)
                    activeOutSampleRate = sr
                    activeOutChannels = ch
                }
            }
        } catch (t: Throwable) {
            onLog("Audio capture stopped or unsupported: ${t.message}")
        } finally {
            val wasRunning = running.getAndSet(false)
            runCatching { record?.stop() }
            runCatching { record?.release() }
            runCatching { codec?.stop() }
            runCatching { codec?.release() }
            restoreSpeakerIfMuted()
            if (wasRunning) {
                onStateChanged(false)
            }
        }
    }

    private fun drainEncoderOutputs(
        codec: MediaCodec,
        info: MediaCodec.BufferInfo,
        currentSr: Int,
        currentCh: Int
    ): Pair<Int, Int> {
        var outSr = currentSr
        var outCh = currentCh
        while (true) {
            val outIdx = codec.dequeueOutputBuffer(info, 0L)
            if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                runCatching {
                    val outFmt = codec.outputFormat
                    if (outFmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                        val sr = outFmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        if (sr > 0) outSr = sr
                    }
                    if (outFmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                        val ch = outFmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        if (ch in 1..2) outCh = ch
                    }
                }
                continue
            }
            if (outIdx < 0) break
            try {
                val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                val outBuf = codec.getOutputBuffer(outIdx)
                if (!isConfig && outBuf != null && info.size > 0) {
                    outBuf.position(info.offset)
                    outBuf.limit(info.offset + info.size)
                    val raw = ByteArray(info.size)
                    outBuf.get(raw)
                    val stripped = stripAdtsIfPresent(raw)
                    if (stripped.isNotEmpty()) {
                        val ptsUs = if (info.presentationTimeUs > 0L) {
                            info.presentationTimeUs
                        } else {
                            System.nanoTime() / 1_000L
                        }
                        onEncodedAudio(CODEC_AAC_LC, 0, outCh, outSr, ptsUs, stripped)
                    }
                }
            } finally {
                runCatching { codec.releaseOutputBuffer(outIdx, false) }
            }
        }
        return outSr to outCh
    }

    private fun stripAdtsIfPresent(bytes: ByteArray): ByteArray {
        if (bytes.size > 7 && bytes[0] == 0xFF.toByte() && (bytes[1].toInt() and 0xF0) == 0xF0) {
            val protectionAbsent = bytes[1].toInt() and 0x01
            val headerLen = if (protectionAbsent == 1) 7 else 9
            if (bytes.size > headerLen) {
                return bytes.copyOfRange(headerLen, bytes.size)
            }
        }
        return bytes
    }
}
