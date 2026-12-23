import UIKit
import Flutter
import BackgroundTasks

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
    private let bgSyncTaskIdentifier = "com.cognitrack.sync"
    private(set) var backgroundSyncChannel: FlutterMethodChannel?
    private(set) var screenTimeChannel: FlutterMethodChannel?

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: bgSyncTaskIdentifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            DispatchQueue.main.async { self.handleBackgroundSync(task: refresh) }
        }
        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    // UIScene creates the storyboard's implicit Flutter engine after launch.
    // Register plugins and app channels against that engine, not window.
    func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
        GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
        let messenger = engineBridge.applicationRegistrar.messenger()
        screenTimeChannel = ScreenTimeAuthorization.register(messenger: messenger)
        backgroundSyncChannel = FlutterMethodChannel(
            name: "com.cognitrack/sync", binaryMessenger: messenger
        )
    }

    // Called by the scene lifecycle, and when iOS delivers a refresh task.
    func scheduleBackgroundSync() {
        let request = BGAppRefreshTaskRequest(identifier: bgSyncTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print("[CogniTrack] Failed to schedule BGAppRefresh: \(error)")
        }
    }

    private func handleBackgroundSync(task: BGAppRefreshTask) {
        scheduleBackgroundSync()
        guard let channel = backgroundSyncChannel else {
            task.setTaskCompleted(success: false)
            return
        }

        // Flutter needs the main run loop. Expiration and reply may race;
        // finish once on that queue, never block waiting for Dart.
        var completed = false
        let finish: (Bool) -> Void = { success in
            DispatchQueue.main.async {
                guard !completed else { return }
                completed = true
                task.setTaskCompleted(success: success)
            }
        }
        task.expirationHandler = { finish(false) }
        channel.invokeMethod("triggerBackgroundSync", arguments: nil) { result in
            let outcome = result as? String ?? ""
            finish(["synced", "queuedForRetry", "skippedDemo"].contains(outcome))
        }
    }
}
