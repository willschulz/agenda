package com.willschulz.agenda.remote

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull

/** Parsing the Mac's answers about meetings (remote_meetings.py). */
object MeetingWire {
    private val json = Json { ignoreUnknownKeys = true }

    /** A reply without a state isn't the Mac's (a proxy's error page, a cut-off body): retry later. */
    fun parseReply(text: String, code: Int = 200): MeetingReply {
        val o = runCatching { json.parseToJsonElement(text).jsonObject }.getOrNull()
        if (o == null || (code in 200..299 && o.str("state") == null)) {
            throw MacException.Failed(code, "Your Mac answered, but not as expected.")
        }
        return reply(o)
    }

    fun parseStatus(text: String): Map<String, MeetingReply> {
        val o = json.parseToJsonElement(text).jsonObject["meetings"] as? JsonObject ?: return emptyMap()
        return o.mapNotNull { (id, value) -> (value as? JsonObject)?.let { id to reply(it) } }.toMap()
    }

    private fun reply(o: JsonObject) = MeetingReply(
        state = o.str("state") ?: "unknown",
        received = o.long("received"),
        macMeetingId = o.long("mac_meeting_id"),
        folder = o.str("folder"),
        detail = o.str("detail"),
    )

    private fun JsonObject.str(key: String) = (this[key] as? kotlinx.serialization.json.JsonPrimitive)
        ?.takeIf { it.isString }?.contentOrNull
    private fun JsonObject.long(key: String) = runCatching { this[key]?.jsonPrimitive?.longOrNull }.getOrNull()
}
