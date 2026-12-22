package com.willschulz.agenda.meetings

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaRecorder
import java.io.File
import java.io.FileOutputStream
import kotlin.math.log10
import kotlin.math.sqrt

/** Where the 16 kHz mono 16-bit samples come from: the microphone, or (debug builds only) a test file. */
interface PcmSource {
    val sampleRate: Int
    /** The AudioRecord session, to recognise this app's recording in the system's callbacks. */
    val sessionId: Int? get() = null
    fun start()
    /** Blocks until samples arrive; the count, or a negative number on an error. */
    fun read(buffer: ShortArray): Int
    fun release()
}

/** The phone's microphone, tuned for speech recognition (no automatic gain riding the level). */
class MicSource : PcmSource {
    override val sampleRate = Adts.SAMPLE_RATE
    private val record: AudioRecord

    init {
        val min = AudioRecord.getMinBufferSize(sampleRate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        @SuppressLint("MissingPermission") // checked before the service starts
        val r = AudioRecord(
            MediaRecorder.AudioSource.VOICE_RECOGNITION, sampleRate, AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT, maxOf(min, sampleRate) * 2,
        )
        if (r.state != AudioRecord.STATE_INITIALIZED) {
            r.release()
            throw IllegalStateException("The microphone isn’t available.")
        }
        record = r
    }

    override val sessionId: Int get() = record.audioSessionId
    override fun start() = record.startRecording()
    override fun read(buffer: ShortArray): Int = record.read(buffer, 0, buffer.size)
    override fun release() {
        runCatching { record.stop() }
        record.release()
    }
}

/** AAC-LC at 48 kbit/s from 16 kHz mono PCM, each frame written as ADTS. About 21 MB an hour. */
class AacEncoder(private val sampleRate: Int, bitRate: Int = 48_000) {
    private val codec: MediaCodec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
    private val info = MediaCodec.BufferInfo()

    init {
        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, 1).apply {
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            setInteger(MediaFormat.KEY_BIT_RATE, bitRate)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16_384)
        }
        codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        codec.start()
    }

    /** Feeds samples (blocking until the codec takes them) and writes whatever frames are ready. */
    fun encode(samples: ShortArray, count: Int, ptsMicros: Long, out: (ByteArray) -> Unit) {
        var offset = 0
        while (offset < count) {
            val index = codec.dequeueInputBuffer(10_000)
            if (index >= 0) {
                val input = codec.getInputBuffer(index)!!
                input.clear()
                input.order(java.nio.ByteOrder.nativeOrder()) // PCM in the codec's own byte order
                val n = minOf(count - offset, input.remaining() / 2)
                input.asShortBuffer().put(samples, offset, n)
                val pts = ptsMicros + offset * 1_000_000L / sampleRate
                codec.queueInputBuffer(index, 0, n * 2, pts, 0)
                offset += n
            }
            drain(out, endOfStream = false)
        }
        drain(out, endOfStream = false)
    }

    /** Flushes the last frames. */
    fun finish(out: (ByteArray) -> Unit) {
        val index = codec.dequeueInputBuffer(100_000)
        if (index >= 0) codec.queueInputBuffer(index, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
        drain(out, endOfStream = true)
        codec.stop()
        codec.release()
    }

    private fun drain(out: (ByteArray) -> Unit, endOfStream: Boolean) {
        val deadline = System.nanoTime() + 2_000_000_000L
        while (true) {
            val index = codec.dequeueOutputBuffer(info, if (endOfStream) 10_000 else 0)
            when {
                index >= 0 -> {
                    val config = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
                    if (!config && info.size > 0) {
                        val buffer = codec.getOutputBuffer(index)!!
                        buffer.position(info.offset)
                        val frame = ByteArray(info.size)
                        buffer.get(frame)
                        out(Adts.header(frame.size, sampleRate) + frame)
                    }
                    codec.releaseOutputBuffer(index, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
                }
                index == MediaCodec.INFO_TRY_AGAIN_LATER -> if (!endOfStream || System.nanoTime() > deadline) return
                else -> Unit // format changed: ADTS headers carry what's needed
            }
        }
    }
}

/**
 * Records one meeting on its own thread: samples in, AAC frames appended to
 * the meeting's audio.aac, flushed to disk every [SYNC_EVERY_MILLIS]. While
 * [paused], samples are read and dropped (that stretch isn't recorded).
 */
class RecordingEngine(
    private val audio: File,
    private val source: PcmSource,
    private val onProgress: (elapsedMillis: Long, level: Float) -> Unit,
    private val onSync: (elapsedMillis: Long) -> Unit,
    private val onError: (String) -> Unit,
) {
    @Volatile var paused = false
    @Volatile private var stopping = false
    @Volatile var samplesWritten = 0L
        private set
    private var thread: Thread? = null

    val elapsedMillis: Long get() = samplesWritten * 1000 / source.sampleRate

    fun start() {
        // A recording resumed after the app came back keeps its earlier audio.
        samplesWritten = Adts.repair(audio).frames * Adts.SAMPLES_PER_FRAME
        val encoder = AacEncoder(source.sampleRate)
        source.start()
        thread = Thread({ loop(encoder) }, "agenda-recorder").apply {
            priority = Thread.MAX_PRIORITY
            start()
        }
    }

    /** Stops, writes the last frames, and returns once the file is complete on disk. */
    fun stop() {
        stopping = true
        thread?.join(5_000)
    }

    private fun loop(encoder: AacEncoder) {
        val buffer = ShortArray(source.sampleRate / 10) // 100 ms
        FileOutputStream(audio, true).use { out ->
            val write: (ByteArray) -> Unit = { out.write(it) }
            var lastSync = System.currentTimeMillis()
            try {
                while (!stopping) {
                    val n = source.read(buffer)
                    if (n < 0) {
                        onError("The microphone stopped working ($n).")
                        break
                    }
                    if (n == 0) continue
                    val level = level(buffer, n)
                    if (paused) {
                        onProgress(elapsedMillis, 0f)
                        continue
                    }
                    encoder.encode(buffer, n, samplesWritten * 1_000_000L / source.sampleRate, write)
                    samplesWritten += n
                    onProgress(elapsedMillis, level)
                    val now = System.currentTimeMillis()
                    if (now - lastSync >= SYNC_EVERY_MILLIS) {
                        out.flush()
                        out.fd.sync()
                        lastSync = now
                        onSync(elapsedMillis)
                    }
                }
            } catch (error: Exception) {
                onError("Recording failed: ${error.message}")
            } finally {
                runCatching { encoder.finish(write) }
                runCatching { out.flush(); out.fd.sync() }
                runCatching { source.release() }
            }
        }
    }

    companion object {
        const val SYNC_EVERY_MILLIS = 2_000L

        /** 0..1 on a decibel scale from -60 dBFS, for the level meter. */
        fun level(buffer: ShortArray, n: Int): Float {
            var sum = 0.0
            for (i in 0 until n) {
                val v = buffer[i] / 32768.0
                sum += v * v
            }
            val rms = sqrt(sum / n.coerceAtLeast(1))
            val db = if (rms <= 0) -60.0 else 20 * log10(rms)
            return ((db + 60) / 60).toFloat().coerceIn(0f, 1f)
        }
    }
}
