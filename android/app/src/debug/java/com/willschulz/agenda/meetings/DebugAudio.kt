package com.willschulz.agenda.meetings

import android.content.Context
import java.io.File
import java.io.RandomAccessFile

/**
 * Debug builds only (the release build's DebugAudio returns null): when
 * `files/debug-input.wav` exists in the app's private storage, the recorder
 * reads it instead of the microphone, at real-time speed, then silence. This
 * is how emulator tests record real speech without the computer's
 * microphone. Push one with:
 *
 *     adb push speech.wav /data/local/tmp/
 *     adb shell run-as com.willschulz.agenda.debug cp /data/local/tmp/speech.wav files/debug-input.wav
 *
 * The file must be 16-bit PCM WAV, mono, 16 kHz.
 */
object DebugAudio {
    fun source(context: Context): PcmSource? {
        val file = File(context.filesDir, "debug-input.wav")
        return if (file.isFile) WavSource(file) else null
    }
}

private class WavSource(file: File) : PcmSource {
    override val sampleRate = 16_000
    private val raf = RandomAccessFile(file, "r")
    private var dataEnd = 0L
    private var started = 0L
    private var delivered = 0L

    init {
        // Find the "data" chunk.
        raf.seek(12)
        val head = ByteArray(8)
        while (raf.filePointer + 8 <= raf.length()) {
            raf.readFully(head)
            val id = String(head, 0, 4, Charsets.US_ASCII)
            val size = (head[4].toLong() and 0xFF) or ((head[5].toLong() and 0xFF) shl 8) or
                ((head[6].toLong() and 0xFF) shl 16) or ((head[7].toLong() and 0xFF) shl 24)
            if (id == "data") { dataEnd = raf.filePointer + size; break }
            raf.seek(raf.filePointer + size + (size and 1))
        }
    }

    override fun start() { started = System.nanoTime() }

    override fun read(buffer: ShortArray): Int {
        // Real time: wait until these samples would have been spoken.
        val due = started + (delivered + buffer.size) * 1_000_000_000L / sampleRate
        val wait = due - System.nanoTime()
        if (wait > 0) Thread.sleep(wait / 1_000_000, (wait % 1_000_000).toInt())
        val bytes = ByteArray(buffer.size * 2)
        val left = (dataEnd - raf.filePointer).coerceAtLeast(0)
        val n = if (left > 0) raf.read(bytes, 0, minOf(bytes.size.toLong(), left).toInt()).coerceAtLeast(0) else 0
        for (i in buffer.indices) {
            buffer[i] = if (i * 2 + 1 < n) ((bytes[i * 2].toInt() and 0xFF) or (bytes[i * 2 + 1].toInt() shl 8)).toShort() else 0
        }
        delivered += buffer.size
        return buffer.size
    }

    override fun release() = raf.close()
}
