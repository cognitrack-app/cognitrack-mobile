package com.cognitrack.cognitrack_mobile

import android.content.Context
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequest.Builder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import java.util.concurrent.TimeUnit

object WorkManagerScheduler {
    private const val PERIODIC_SYNC_WORK_NAME = "cognitrack-periodic-sync"
    private const val HOURLY_SYNC_WORK_NAME = "cognitrack-hourly-sync"
    private const val PERIODIC_INTERVAL_MINUTES = 15
    private const val HOURLY_INTERVAL_HOURS = 1

    fun schedule(app: Context) {
        if (BuildConfig.IS_DEMO) return
        // WorkManager's AndroidX initializer owns process initialization.
        // KEEP avoids resetting the schedule on Activity recreation.
        // Periodic sync every 15 minutes
        val syncRequest = Builder(
            SyncWorker::class.java,
            PERIODIC_INTERVAL_MINUTES.toLong(), TimeUnit.MINUTES
        )
            .setInitialDelay(PERIODIC_INTERVAL_MINUTES.toLong(), TimeUnit.MINUTES)
            .addTag(PERIODIC_SYNC_WORK_NAME)
            .build()

        WorkManager.getInstance(app)
            .enqueueUniquePeriodicWork(
                PERIODIC_SYNC_WORK_NAME,
                ExistingPeriodicWorkPolicy.KEEP,
                syncRequest
            )

        // Hourly sync for full metrics computation
        val hourlyRequest = Builder(
            HourlySyncWorker::class.java,
            HOURLY_INTERVAL_HOURS.toLong(), TimeUnit.HOURS
        )
            .setInitialDelay(HOURLY_INTERVAL_HOURS.toLong(), TimeUnit.HOURS)
            .addTag(HOURLY_SYNC_WORK_NAME)
            .build()

        WorkManager.getInstance(app)
            .enqueueUniquePeriodicWork(
                HOURLY_SYNC_WORK_NAME,
                ExistingPeriodicWorkPolicy.KEEP,
                hourlyRequest
            )
    }
}

/**
 * Worker that triggers a phone sync when the app is in the background.
 * Writes a data-free sync trigger marker for Dart to check on startup.
 */
class SyncWorker(appContext: Context, workerParams: WorkerParameters)
    : Worker(appContext, workerParams) {

    override fun doWork(): Result {
        if (BuildConfig.IS_DEMO || CaptureBoundary.current() == null) return Result.success()
        try {
            // Buffer a sync trigger event via SyncTriggerStore so the Dart
            // side drains it on next app resume or event insert.
            SyncTriggerStore.appendSyncTrigger(applicationContext)
            return Result.success()
        } catch (e: Exception) {
            return Result.failure()
        }
    }
}

/**
 * Worker that runs a full hourly sync for metrics computation.
 */
class HourlySyncWorker(appContext: Context, workerParams: WorkerParameters)
    : Worker(appContext, workerParams) {

    override fun doWork(): Result {
        if (BuildConfig.IS_DEMO || CaptureBoundary.current() == null) return Result.success()
        try {
            SyncTriggerStore.appendSyncTrigger(applicationContext)
            return Result.success()
        } catch (e: Exception) {
            return Result.failure()
        }
    }
}