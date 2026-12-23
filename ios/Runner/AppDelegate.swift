import UIKit
import Flutter
import BackgroundTasks

@main
@objc class AppDelegate: FlutterAppDelegate {
    private let bgSyncTaskIdentifier = "com.cognitrack.sync"

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        GeneratedPluginRegistrant.register(with: self)
        
        // Register BGAppRefresh task for background sync
        BGTaskScheduler.shared.register(forTaskWithIdentifier: bgSyncTaskIdentifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            DispatchQueue.main.async { self.handleBackgroundSync(task: refresh) }
        }
        
        let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
        
        // Phase 3D: register the Screen Time authorization probe once the
        // Flutter view controller exists (super.application creates
        // window/rootViewController). If it is missing the Dart side sees
        // MissingPluginException and degrades to "unsupported" — honest
        // failure instead of a fabricated "granted".
        if let controller = window?.rootViewController as? FlutterViewController {
            ScreenTimeAuthorization.register(on: controller)
        }
        
        return launched
    }

    // ── iOS foreground sync ───────────────────────────────────────────────
    // As per Architecture v6.0: sync fires on applicationDidBecomeActive.
    // Full DeviceActivityMonitor extension is wired in Phase 5.
    override func applicationDidBecomeActive(_ application: UIApplication) {
        super.applicationDidBecomeActive(application)
        // ForegroundSync Dart observer handles sync trigger via
        // AppLifecycleState.resumed — no additional native code needed here.
        
        // Schedule next background refresh
        scheduleBackgroundSync()
    }
    
    override func applicationDidEnterBackground(_ application: UIApplication) {
        super.applicationDidEnterBackground(application)
        // Schedule background sync when app enters background
        scheduleBackgroundSync()
    }
    
    private func scheduleBackgroundSync() {
        let request = BGAppRefreshTaskRequest(identifier: bgSyncTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60) // 15 minutes
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print("[CogniTrack] Failed to schedule BGAppRefresh: \(error)")
        }
    }
    
    private func handleBackgroundSync(task: BGAppRefreshTask) {
        // Schedule next refresh
        scheduleBackgroundSync()
        
        // A Flutter callback needs the main run loop. Never block it waiting
        // for the reply, and complete the task at most once on that queue.
        guard let controller = window?.rootViewController as? FlutterViewController else {
            task.setTaskCompleted(success: false)
            return
        }
        var completed = false
        let finish: (Bool) -> Void = { success in
            DispatchQueue.main.async {
                guard !completed else { return }
                completed = true
                task.setTaskCompleted(success: success)
            }
        }
        task.expirationHandler = { finish(false) }
        let channel = FlutterMethodChannel(name: "com.cognitrack/sync", binaryMessenger: controller.binaryMessenger)
        channel.invokeMethod("triggerBackgroundSync", arguments: nil) { result in
            // Phase 3D.6: Dart returns the honest SyncResult name
            // ("synced", "queuedForRetry", "skippedDemo", "unauthenticated",
            // "busy", "error") or a FlutterError. Only outcomes where the
            // task actually did its job count as success — a queued-for-retry
            // snapshot is a completed task (the durable outbox owns the
            // retry), while unauthenticated/busy/error let iOS reschedule.
            if result is FlutterError {
                finish(false)
                return
            }
            let outcome = (result as? String) ?? ""
            finish(["synced", "queuedForRetry", "skippedDemo"].contains(outcome))
        }
    }
}
