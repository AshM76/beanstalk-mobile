import Flutter
import UIKit
import FirebaseCore
import FirebaseMessaging

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  // APNs state, kept natively so it survives the gap between iOS delivering the
  // token and Flutter/Firebase being ready to receive it. The token callback can
  // fire before the Dart side has initialized Firebase; if it is only handed to
  // Messaging at callback time it can be dropped, and getAPNSToken() stays null
  // forever (the exact failure TestFlight builds 9-13 hit). Dart re-applies it
  // via the "app/push" channel once Firebase is up.
  private var apnsDeviceToken: Data?
  private var apnsStatus = "Not requested yet"

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Configure Firebase natively at launch so FirebaseMessaging has the default
    // app before it swizzles the APNs handlers.
    FirebaseApp.configure()
    // Explicitly register for remote notifications. Relying on
    // firebase_messaging's automatic registration left getAPNSToken() null on
    // device (permission granted, but no APNs token ever delivered). Calling
    // this ourselves guarantees iOS delivers the token to the callbacks below.
    application.registerForRemoteNotifications()
    apnsStatus = "Asked iOS for a push address"
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    apnsDeviceToken = deviceToken
    apnsStatus = "iOS gave the app a push address"
    // Hand it to Firebase now too — this may be too early (Dart re-applies via
    // the channel below), but is harmless and helps when Firebase IS ready.
    Messaging.messaging().apnsToken = deviceToken
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
  }

  override func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    apnsStatus = "iOS error: \(error.localizedDescription)"
    NSLog("[Push] didFailToRegisterForRemoteNotifications: \(error.localizedDescription)")
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    // "app/push" channel: lets Dart read the native APNs status (user-visible
    // diagnostics without a debugger) and re-apply the retained APNs token to
    // FirebaseMessaging after Firebase initializes on the Dart side.
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "app/push") else { return }
    let channel = FlutterMethodChannel(name: "app/push", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterError(code: "gone", message: "AppDelegate deallocated", details: nil))
        return
      }
      switch call.method {
      case "apnsStatus":
        result(self.apnsStatus)
      case "applyApnsToken":
        if let token = self.apnsDeviceToken {
          Messaging.messaging().apnsToken = token
          result(true)
        } else {
          result(false)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
