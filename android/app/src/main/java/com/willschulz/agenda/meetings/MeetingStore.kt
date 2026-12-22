package com.willschulz.agenda.meetings

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.json.Json
import java.io.File
import java.io.FileOutputStream

/**
 * Recordings on this phone, one folder each in app-private storage:
 * `meetings/<id>/meeting.json` (details and upload state) and
 * `meetings/<id>/audio.aac` (ADTS AAC, readable up to the last whole frame
 * even after a crash). Nothing here is backed up or shared with other apps.
 *
 * Plain files rather than Room: the audio has to be files anyway, each
 * meeting is written on its own, and a crash mid-write leaves the previous
 * meeting.json (writes go to a temporary file that's renamed over it).
 */
class MeetingStore(private val root: File) {
    private val lock = Any()
    private val _meetings = MutableStateFlow(load())
    /** Newest first. */
    val meetings: StateFlow<List<Meeting>> = _meetings.asStateFlow()

    fun folder(id: String): File = File(root, id)
    fun audioFile(id: String): File = File(folder(id), AUDIO_FILE)
    fun get(id: String): Meeting? = _meetings.value.firstOrNull { it.id == id }

    fun create(meeting: Meeting): Meeting = synchronized(lock) {
        folder(meeting.id).mkdirs()
        write(meeting)
        publish()
        meeting
    }

    /** Changes one meeting (no-op if it's gone) and returns the new version. */
    fun update(id: String, change: (Meeting) -> Meeting): Meeting? = synchronized(lock) {
        val current = read(id) ?: return null
        val next = change(current)
        if (next != current) {
            write(next)
            publish()
        }
        next
    }

    fun deleteAudio(id: String) = synchronized(lock) {
        audioFile(id).delete()
        update(id) { it.copy(audioDeleted = true) }
    }

    fun delete(id: String) = synchronized(lock) {
        folder(id).deleteRecursively()
        publish()
    }

    /** Bytes free where recordings are written. */
    fun usableSpace(): Long = root.apply { mkdirs() }.usableSpace

    private fun read(id: String): Meeting? = runCatching {
        json.decodeFromString(Meeting.serializer(), File(folder(id), META_FILE).readText())
    }.getOrNull()

    private fun write(meeting: Meeting) {
        val dir = folder(meeting.id).apply { mkdirs() }
        val tmp = File(dir, "$META_FILE.tmp")
        FileOutputStream(tmp).use { out ->
            out.write(json.encodeToString(Meeting.serializer(), meeting).toByteArray())
            out.fd.sync()
        }
        if (!tmp.renameTo(File(dir, META_FILE))) throw java.io.IOException("couldn't save ${meeting.id}")
    }

    private fun load(): List<Meeting> =
        (root.listFiles()?.filter { it.isDirectory } ?: emptyList())
            .mapNotNull { read(it.name) }
            .sortedByDescending { it.startedAtMillis }

    private fun publish() { _meetings.value = load() }

    companion object {
        const val AUDIO_FILE = "audio.aac"
        const val META_FILE = "meeting.json"
        val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    }
}
