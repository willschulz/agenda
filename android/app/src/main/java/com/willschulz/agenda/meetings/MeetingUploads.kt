package com.willschulz.agenda.meetings

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import com.willschulz.agenda.container
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/**
 * When the uploader runs: at once when a recording stops, the app opens or
 * the network comes back ([kick]), and otherwise as a JobScheduler job (any
 * network, kept across restarts) at the time the uploader asked for. No
 * Google Play services and no WorkManager: the platform's own scheduler.
 */
class MeetingUploads(
    private val context: Context,
    private val uploader: MeetingUploader,
    private val scope: CoroutineScope,
) {
    private var running: Job? = null

    /** Try every recording now, ignoring the waits, then schedule what's left. */
    fun kick() {
        if (running?.isActive == true) return
        running = scope.launch {
            uploader.clearWaits()
            schedule(runCatching { uploader.runOnce() }.getOrElse { 60_000L })
        }
    }

    /** One pass now, respecting the waits (the Meetings screen calls this while open). */
    fun nudge() {
        if (running?.isActive == true) return
        running = scope.launch { schedule(runCatching { uploader.runOnce() }.getOrElse { 60_000L }) }
    }

    fun schedule(delayMillis: Long?) {
        val jobs = context.getSystemService(JobScheduler::class.java) ?: return
        if (delayMillis == null) {
            jobs.cancel(JOB_ID)
            return
        }
        val info = JobInfo.Builder(JOB_ID, ComponentName(context, MeetingUploadJob::class.java))
            .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
            .setMinimumLatency(delayMillis.coerceAtLeast(1_000))
            .setPersisted(true)
            .setBackoffCriteria(30_000, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
            .build()
        jobs.schedule(info)
    }

    companion object {
        const val JOB_ID = 4100
    }
}

class MeetingUploadJob : JobService() {
    private var work: Job? = null

    override fun onStartJob(params: JobParameters): Boolean {
        val c = applicationContext.container
        work = c.scope.launch {
            val next = runCatching { c.meetingUploader.runOnce() }.getOrElse { 60_000L }
            c.meetingUploads.schedule(next)
            jobFinished(params, false)
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        work?.cancel()
        return true // try again; the upload goes on from where the Mac says it stopped
    }
}
