package com.willschulz.agenda.meetings

import java.io.File
import java.io.RandomAccessFile
import java.security.MessageDigest

/**
 * ADTS: AAC frames each with a 7-byte header. Recorded this way, the file is
 * playable up to the last frame written, so a crash or a killed app loses at
 * most the frames not yet on disk; [repair] cuts a half-written last frame.
 * Agenda for Mac reads `.aac` (ADTS) with AVFoundation, as it does `.m4a`.
 */
object Adts {
    const val SAMPLE_RATE = 16_000
    const val CHANNELS = 1
    const val SAMPLES_PER_FRAME = 1024
    private val RATES = intArrayOf(96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350)

    /** The header for one AAC-LC frame of [payloadLength] bytes. */
    fun header(payloadLength: Int, sampleRate: Int = SAMPLE_RATE, channels: Int = CHANNELS): ByteArray {
        val rateIndex = RATES.indexOf(sampleRate).also { require(it >= 0) { "unsupported rate $sampleRate" } }
        val length = payloadLength + 7
        val profile = 1 // AAC LC (object type 2, minus one)
        return byteArrayOf(
            0xFF.toByte(),
            0xF1.toByte(), // MPEG-4, layer 0, no CRC
            ((profile shl 6) or (rateIndex shl 2) or (channels shr 2)).toByte(),
            (((channels and 3) shl 6) or (length shr 11)).toByte(),
            ((length shr 3) and 0xFF).toByte(),
            (((length and 7) shl 5) or 0x1F).toByte(),
            0xFC.toByte(),
        )
    }

    data class Scan(val validBytes: Long, val frames: Long, val sampleRate: Int) {
        val durationMillis: Long get() = if (sampleRate == 0) 0 else frames * SAMPLES_PER_FRAME * 1000 / sampleRate
    }

    /** Walks the frames: how many bytes are whole frames, and how many frames. */
    fun scan(file: File): Scan {
        if (!file.exists()) return Scan(0, 0, SAMPLE_RATE)
        RandomAccessFile(file, "r").use { raf ->
            val size = raf.length()
            var pos = 0L
            var frames = 0L
            var rate = SAMPLE_RATE
            val head = ByteArray(7)
            while (pos + 7 <= size) {
                raf.seek(pos)
                raf.readFully(head)
                val b0 = head[0].toInt() and 0xFF
                val b1 = head[1].toInt() and 0xFF
                if (b0 != 0xFF || (b1 and 0xF6) != 0xF0) break
                val length = ((head[3].toInt() and 0x3) shl 11) or ((head[4].toInt() and 0xFF) shl 3) or
                    ((head[5].toInt() and 0xFF) shr 5)
                if (length < 7 || pos + length > size) break
                if (frames == 0L) RATES.getOrNull((head[2].toInt() shr 2) and 0xF)?.let { rate = it }
                pos += length
                frames++
            }
            return Scan(pos, frames, rate)
        }
    }

    /** Cuts anything after the last whole frame (a crash mid-write). */
    fun repair(file: File): Scan {
        val scan = scan(file)
        if (file.exists() && file.length() != scan.validBytes) {
            RandomAccessFile(file, "rw").use { it.setLength(scan.validBytes) }
        }
        return scan
    }

    fun sha256(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(1 shl 16)
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                digest.update(buffer, 0, n)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }
}
