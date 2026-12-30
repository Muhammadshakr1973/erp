import 'dart:async';
import 'dart:io' show Platform;

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../api_client.dart';
import '../network/api_constants.dart';

const AndroidNotificationChannel _gardiNotificationChannel =
    AndroidNotificationChannel(
  'gardi_notifications',
  'ئاگادارکردنەوەکانی گەردی',
  description: 'ئاگادارکردنەوە گرنگەکانی سیستەمی GARDI ERP',
  importance: Importance.high,
  playSound: true,
);

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    await Firebase.initializeApp();
  } catch (e) {
    debugPrint('FCM background init skipped: $e');
  }
}

class PushNotificationService {
  PushNotificationService._();

  static final PushNotificationService instance = PushNotificationService._();

  final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();

  bool _initialized = false;
  bool _firebaseReady = false;
  String? _currentToken;
  StreamSubscription<String>? _tokenRefreshSub;
  StreamSubscription<RemoteMessage>? _foregroundSub;

  bool get _isSupportedPlatform =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  Future<void> initialize() async {
    if (_initialized || !_isSupportedPlatform) return;
    _initialized = true;

    try {
      await Firebase.initializeApp();
      _firebaseReady = true;
    } catch (e) {
      // Fails safely until google-services.json / GoogleService-Info.plist is added.
      debugPrint('Firebase not configured yet; push notifications disabled: $e');
      return;
    }

    try {
      FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);

      await _initLocalNotifications();

      await FirebaseMessaging.instance.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );

      await FirebaseMessaging.instance
          .setForegroundNotificationPresentationOptions(
        alert: true,
        badge: true,
        sound: true,
      );

      _foregroundSub?.cancel();
      _foregroundSub = FirebaseMessaging.onMessage.listen(_showForegroundNotification);
    } catch (e) {
      debugPrint('Push notification setup error: $e');
    }
  }

  Future<void> _initLocalNotifications() async {
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const iosInit = DarwinInitializationSettings();
    const initSettings = InitializationSettings(
      android: androidInit,
      iOS: iosInit,
    );

    await _localNotifications.initialize(initSettings);

    final androidPlugin =
        _localNotifications.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    await androidPlugin?.createNotificationChannel(_gardiNotificationChannel);
  }

  Future<void> _showForegroundNotification(RemoteMessage message) async {
    final notification = message.notification;
    final title = notification?.title ?? message.data['title']?.toString();
    final body = notification?.body ?? message.data['body']?.toString();

    if ((title == null || title.isEmpty) && (body == null || body.isEmpty)) {
      return;
    }

    final notificationDetails = NotificationDetails(
      android: AndroidNotificationDetails(
        _gardiNotificationChannel.id,
        _gardiNotificationChannel.name,
        channelDescription: _gardiNotificationChannel.description,
        importance: Importance.high,
        priority: Priority.high,
        playSound: true,
      ),
      iOS: const DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
      ),
    );

    final id = message.hashCode;
    await _localNotifications.show(
      id,
      title,
      body,
      notificationDetails,
    );
  }

  Future<void> syncTokenWithBackend(ApiClient api) async {
    if (!_isSupportedPlatform || !_firebaseReady) return;

    try {
      final token = await FirebaseMessaging.instance.getToken();
      if (token != null && token.isNotEmpty) {
        _currentToken = token;
        await _sendTokenToServer(api, token);
      }

      _tokenRefreshSub?.cancel();
      _tokenRefreshSub = FirebaseMessaging.instance.onTokenRefresh.listen(
        (newToken) {
          _currentToken = newToken;
          unawaited(_sendTokenToServer(api, newToken));
        },
      );
    } catch (e) {
      debugPrint('Failed to sync FCM token: $e');
    }
  }

  Future<void> _sendTokenToServer(ApiClient api, String token) async {
    final deviceType = Platform.isIOS ? 'ios' : 'android';
    final deviceName = Platform.isIOS ? 'iOS Device' : 'Android Device';

    try {
      await api.client.post(
        ApiConstants.deviceToken,
        data: {
          'token': token,
          'device_token': token,
          'device_type': deviceType,
          'device_name': deviceName,
        },
      );
    } catch (e) {
      debugPrint('Failed to register device token on server: $e');
    }
  }

  Future<void> unregisterToken(ApiClient api) async {
    _tokenRefreshSub?.cancel();
    _tokenRefreshSub = null;

    if (!_isSupportedPlatform || !_firebaseReady) return;

    try {
      final token = _currentToken ?? await FirebaseMessaging.instance.getToken();
      if (token == null || token.isEmpty) return;

      await api.client.delete(
        ApiConstants.deviceToken,
        data: {'token': token, 'device_token': token},
      );
      _currentToken = null;
    } catch (e) {
      debugPrint('Failed to unregister device token: $e');
    }
  }
}
