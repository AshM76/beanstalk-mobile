// lib/services/notification/push_service.dart
//
// Firebase Cloud Messaging integration: requests permission, obtains the device
// token, registers it with the backend (POST /api/notifications/register-token),
// and renders foreground pushes via a local notification.
//
// Mobile only. On web (used for `flutter run -d chrome` dev) this is a no-op —
// there is no web Firebase config wired up, and dart:io isn't available there.

import 'dart:io' show Platform;

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../api/api_service.dart';

/// Background/terminated-state handler. Must be a top-level function.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  // Notification-type messages are rendered by the OS; nothing to do here.
  // Firebase must be initialized in this isolate before touching any APIs.
  await Firebase.initializeApp();
}

class PushService {
  PushService._();
  static final PushService instance = PushService._();

  final FlutterLocalNotificationsPlugin _local =
      FlutterLocalNotificationsPlugin();
  bool _started = false;

  /// Bridge to AppDelegate: reads the native APNs status line and re-applies
  /// the natively-retained APNs token to FirebaseMessaging. iOS can hand the
  /// app its APNs token before Flutter has initialized Firebase; the native
  /// side keeps it, and [_registerToken] re-applies it once Firebase is ready.
  static const MethodChannel _native = MethodChannel('app/push');

  /// Human-readable state of the push pipeline, newest first. Shown in the
  /// profile settings so a broken link is visible without a debugger.
  String statusLine = 'Not started';

  static const AndroidNotificationChannel _channel = AndroidNotificationChannel(
    'beanstalk_default',
    'Beanstalk',
    description: 'Contest updates, leaderboard changes, and reminders',
    importance: Importance.high,
  );

  /// Initialize FCM. Call once at startup after Firebase.initializeApp() and
  /// ApiService().init(). Idempotent — call it again after login to register
  /// the token now that the user is authenticated.
  Future<void> start() async {
    if (kIsWeb) return; // no web FCM config; keeps chrome dev working

    if (_started) {
      await _registerToken();
      return;
    }
    _started = true;

    try {
      // Local notifications: foreground display + the Android channel.
      const initSettings = InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
      );
      await _local.initialize(initSettings);
      await _local
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>()
          ?.createNotificationChannel(_channel);

      // Permission prompt (iOS, and Android 13+).
      final settings = await FirebaseMessaging.instance.requestPermission();
      if (settings.authorizationStatus == AuthorizationStatus.denied) {
        statusLine = 'Notifications are off — allow them in iOS Settings';
      }

      // iOS: also surface notifications while the app is in the foreground.
      await FirebaseMessaging.instance
          .setForegroundNotificationPresentationOptions(
        alert: true,
        badge: true,
        sound: true,
      );

      FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
      FirebaseMessaging.onMessage.listen(_showForeground);
      FirebaseMessaging.instance.onTokenRefresh.listen((t) {
        ApiService().registerPushToken(t, platform: _platform());
      });

      await _registerToken();
    } catch (e) {
      statusLine = 'Error: $e';
    }
  }

  /// Native APNs status from AppDelegate ("iOS gave the app a push address",
  /// "iOS error: ...", ...). Falls back to a placeholder off-iOS / on error.
  Future<String> _nativeApnsStatus() async {
    if (kIsWeb || !Platform.isIOS) return 'n/a';
    try {
      return await _native.invokeMethod<String>('apnsStatus') ?? 'unknown';
    } catch (_) {
      return 'native channel unavailable';
    }
  }

  Future<void> _registerToken() async {
    try {
      if (!kIsWeb && Platform.isIOS) {
        String? apns;
        for (var i = 0; i < 12; i++) {
          // Re-apply the natively-retained APNs token now that Firebase is
          // initialized on this side — without this, a token delivered before
          // Firebase init is dropped and getAPNSToken() stays null forever.
          try {
            await _native.invokeMethod<bool>('applyApnsToken');
          } catch (_) {}
          try {
            apns = await FirebaseMessaging.instance
                .getAPNSToken()
                .timeout(const Duration(seconds: 10));
          } catch (_) {}
          if (apns != null) break;
          await Future.delayed(const Duration(seconds: 1));
        }
        if (apns == null) {
          // Surface the native truth instead of failing silently: this line is
          // what names the broken link (entitlement, permission, iOS error).
          statusLine = await _nativeApnsStatus();
          return;
        }
      }
      final token = await FirebaseMessaging.instance
          .getToken()
          .timeout(const Duration(seconds: 10));
      if (token == null || token.isEmpty) {
        statusLine = 'No Firebase token (APNs ok)';
        return;
      }
      await ApiService().registerPushToken(token, platform: _platform());
      statusLine = 'Notifications are on for this phone';
    } catch (e) {
      statusLine = 'Error: $e';
    }
  }

  void _showForeground(RemoteMessage m) {
    final n = m.notification;
    if (n == null) return;
    _local.show(
      n.hashCode,
      n.title,
      n.body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _channel.id,
          _channel.name,
          channelDescription: _channel.description,
          importance: Importance.high,
          priority: Priority.high,
          icon: '@mipmap/ic_launcher',
        ),
        iOS: const DarwinNotificationDetails(),
      ),
    );
  }

  String _platform() =>
      Platform.isIOS ? 'ios' : (Platform.isAndroid ? 'android' : 'other');
}
