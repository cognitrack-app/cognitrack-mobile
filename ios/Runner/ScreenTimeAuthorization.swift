import Flutter
import Foundation
import DeviceActivity
import FamilyControls

/// Phase 3D — Screen Time / DeviceActivity authorization probe.
///
/// Reports the REAL authorization state to Dart through the
/// "com.cognitrack/screen_time" MethodChannel, replacing the previous
/// unconditional "iOS always granted" assumption in PermissionsProvider.
///
/// Every API used below was verified against the local iOS 27.2 SDK
/// swiftinterface and is availability-guarded for the iOS 13.0 deployment
/// target:
/// - AuthorizationCenter.authorizationStatus          (iOS 15+)
/// - AuthorizationStatus.approvedWithDataAccess       (iOS 26.4+)
/// - AuthorizationCenter.requestAuthorization(for:)   (iOS 16+)
/// - DeviceActivityAuthorization.isAuthorized         (iOS 17+)
/// - DeviceActivityData.activityData(filteredBy:using:) (iOS 26.4+)
///   The export API itself is intentionally NOT called here — ingestion
///   requires a signed physical device and Apple's data-access entitlement
///   and lands in Phase 3D.3. This probe only reports availability.
enum ScreenTimeAuthorization {

    static let channelName = "com.cognitrack/screen_time"

    /// Registers the probe channel on the Flutter view controller's messenger.
    /// Must be called after `super.application(didFinishLaunchingWithOptions:)`
    /// so that `window?.rootViewController` exists.
    static func register(on controller: FlutterViewController) {
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: controller.binaryMessenger
        )
        channel.setMethodCallHandler { call, result in
            switch call.method {
            case "getStatus":
                result(getStatus())
            case "requestAuthorization":
                requestAuthorization(result: result)
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }

    /// Current authorization snapshot. Never throws — degrades to honest
    /// "unsupported"/"unknown" values instead of guessing.
    static func getStatus() -> [String: Any] {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString

        // iOS 26.4+ is the minimum for Apple's Screen Time data export API.
        var exportSupported = false
        if #available(iOS 26.4, *) { exportSupported = true }

        var authStatus = "unsupported" // iOS < 15: Family Controls unavailable
        if #available(iOS 15.0, *) {
            authStatus = authorizationStatusString()
        }

        var deviceActivityAuthorized = false
        var sharingEnabled = false
        if #available(iOS 17.0, *) {
            deviceActivityAuthorized = DeviceActivityAuthorization.isAuthorized
            sharingEnabled = DeviceActivityAuthorization.sharingEnabled
        }

        return [
            "osVersion": osVersion,
            "exportSupported": exportSupported,
            "authorizationStatus": authStatus,
            "deviceActivityAuthorized": deviceActivityAuthorized,
            "sharingEnabled": sharingEnabled,
        ]
    }

    /// Maps AuthorizationCenter.shared.authorizationStatus to a wire string.
    /// Denial and revocation are indistinguishable in the FamilyControls API —
    /// both surface as .denied (or .notDetermined after a full reset).
    private static func authorizationStatusString() -> String {
        if #available(iOS 26.4, *) {
            switch AuthorizationCenter.shared.authorizationStatus {
            case .notDetermined: return "notDetermined"
            case .denied: return "denied"
            case .approved: return "approved"
            case .approvedWithDataAccess: return "approvedWithDataAccess"
            @unknown default: return "unknown"
            }
        } else {
            switch AuthorizationCenter.shared.authorizationStatus {
            case .notDetermined: return "notDetermined"
            case .denied: return "denied"
            case .approved: return "approved"
            @unknown default: return "unknown"
            }
        }
    }

    /// Requests Apple individual authorization (Family Controls, iOS 16+).
    /// Returns the refreshed status map on success, a FlutterError otherwise.
    static func requestAuthorization(result: @escaping (Any?) -> Void) {
        if #available(iOS 16.0, *) {
            Task { @MainActor in
                do {
                    try await AuthorizationCenter.shared
                        .requestAuthorization(for: .individual)
                    result(getStatus())
                } catch {
                    result(FlutterError(
                        code: "authorization_failed",
                        message: "\(error)",
                        details: nil
                    ))
                }
            }
        } else {
            result(FlutterError(
                code: "unsupported_os",
                message: "Family Controls authorization requires iOS 16+",
                details: nil
            ))
        }
    }
}
