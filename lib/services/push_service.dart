import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class PushService {
  PushService({
    required this._client,
    FirebaseMessaging? messaging,
    FlutterSecureStorage? storage,
  }) : _providedMessaging = messaging,
       _storage = storage ?? const FlutterSecureStorage();

  static const String _tokenStorageKey = 'afterword_fcm_token';

  final SupabaseClient _client;
  final FirebaseMessaging? _providedMessaging;
  FirebaseMessaging get _messaging =>
      _providedMessaging ?? FirebaseMessaging.instance;
  final FlutterSecureStorage _storage;

  final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();

  StreamSubscription<RemoteMessage>? _onMessageSubscription;
  StreamSubscription<String>? _tokenRefreshSubscription;

  bool _initialized = false;
  bool _initializing = false;
  String? _currentUserId;
  DateTime? _lastTokenAttempt;
  static const Duration _tokenCooldown = Duration(seconds: 60);

  bool _permissionDenied = false;
  bool get permissionDenied => _permissionDenied;

  Future<void> initialize() async {
    if (!_isSupportedPlatform()) return;
    if (_initialized) return;
    if (_initializing) return;
    _initializing = true;

    try {
      debugPrint('[PUSH] Initializing PushService...');

      const androidSettings = AndroidInitializationSettings(
        '@mipmap/ic_launcher',
      );
      const darwinSettings = DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      );
      const settings = InitializationSettings(
        android: androidSettings,
        iOS: darwinSettings,
      );
      await _localNotifications.initialize(settings: settings);

      await _localNotifications
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.requestNotificationsPermission();

      final authStatus = await _messaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );
      debugPrint('[PUSH] FCM permission: ${authStatus.authorizationStatus}');

      _permissionDenied =
          authStatus.authorizationStatus == AuthorizationStatus.denied ||
          authStatus.authorizationStatus == AuthorizationStatus.notDetermined;

      // iOS: show FCM notifications natively when app is in foreground
      await _messaging.setForegroundNotificationPresentationOptions(
        alert: true,
        badge: true,
        sound: true,
      );

      _onMessageSubscription = FirebaseMessaging.onMessage.listen((
        message,
      ) async {
        final notification = message.notification;
        if (notification == null ||
            _currentUserId == null ||
            _client.auth.currentUser?.id != _currentUserId) {
          return;
        }
        // iOS already presents foreground alerts through Firebase.
        if (defaultTargetPlatform == TargetPlatform.iOS) return;

        const androidDetails = AndroidNotificationDetails(
          'afterword_push',
          'Afterword alerts',
          channelDescription: 'Remote notifications from Afterword.',
          importance: Importance.high,
          priority: Priority.high,
        );

        const darwinDetails = DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: true,
        );

        await _localNotifications.show(
          id: notification.hashCode,
          title: notification.title,
          body: notification.body,
          notificationDetails: const NotificationDetails(
            android: androidDetails,
            iOS: darwinDetails,
          ),
        );
      });

      _tokenRefreshSubscription = _messaging.onTokenRefresh.listen(
        (token) async {
          try {
            final userId = _currentUserId;
            if (userId == null || _client.auth.currentUser?.id != userId) {
              return;
            }
            await _storage.write(key: _tokenStorageKey, value: token);
            await _upsertToken(userId: userId, token: token);
          } catch (e) {
            debugPrint('[PUSH] Token refresh handling failed: $e');
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          debugPrint('[PUSH] Token refresh stream error: $error');
        },
      );

      _initialized = true;
      debugPrint('[PUSH] Initialized successfully');
    } finally {
      _initializing = false;
    }
  }

  Future<void> onSignIn(String userId) async {
    if (!_isSupportedPlatform()) return;
    if (_client.auth.currentUser?.id != userId) return;
    if (_currentUserId != userId) _lastTokenAttempt = null;
    _currentUserId = userId;
    await initialize();
    if (_currentUserId != userId || _client.auth.currentUser?.id != userId) {
      return;
    }

    // Debounce: skip if we already tried within the cooldown window.
    // Prevents retry spam when FIS_AUTH_ERROR keeps failing.
    final now = DateTime.now();
    if (_lastTokenAttempt != null &&
        now.difference(_lastTokenAttempt!) < _tokenCooldown) {
      return;
    }
    _lastTokenAttempt = now;

    try {
      final token = await _messaging.getToken();
      if (token == null || token.isEmpty) {
        debugPrint('[PUSH] FCM token was null/empty');
        return;
      }

      if (_currentUserId != userId || _client.auth.currentUser?.id != userId) {
        return;
      }
      await _storage.write(key: _tokenStorageKey, value: token);
      await _upsertToken(userId: userId, token: token);
      debugPrint('[PUSH] Token registered in push_devices');
    } catch (e) {
      debugPrint('[PUSH] FCM token fetch failed: $e');
    }
  }

  Future<void> onSignOut() async {
    if (!_isSupportedPlatform()) return;
    final userId = _currentUserId ?? _client.auth.currentUser?.id;
    _currentUserId = null;
    _lastTokenAttempt = null;
    final token = await _storage.read(key: _tokenStorageKey);
    if (_currentUserId != null) return;

    if (token != null && token.isNotEmpty) {
      try {
        if (userId != null && _client.auth.currentUser?.id == userId) {
          await _client
              .from('push_devices')
              .delete()
              .eq('user_id', userId)
              .eq('fcm_token', token);
        }
      } catch (_) {}
    }

    if (_currentUserId != null) return;
    try {
      await _messaging.deleteToken().timeout(const Duration(seconds: 5));
    } catch (_) {
      debugPrint('[PUSH] Could not revoke the device token');
    }
    if (_currentUserId == null) await _storage.delete(key: _tokenStorageKey);
  }

  Future<void> _upsertToken({
    required String userId,
    required String token,
  }) async {
    if (_currentUserId != userId || _client.auth.currentUser?.id != userId) {
      return;
    }
    final platform = _platformName();

    await _client.from('push_devices').upsert({
      'user_id': userId,
      'fcm_token': token,
      'platform': platform,
      'last_seen_at': DateTime.now().toUtc().toIso8601String(),
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    }, onConflict: 'fcm_token');
  }

  String _platformName() {
    if (kIsWeb) return 'web';
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        return 'android';
      case TargetPlatform.iOS:
        return 'ios';
      case TargetPlatform.macOS:
        return 'macos';
      case TargetPlatform.windows:
        return 'windows';
      case TargetPlatform.linux:
        return 'linux';
      case TargetPlatform.fuchsia:
        return 'fuchsia';
    }
  }

  bool _isSupportedPlatform() {
    if (kIsWeb) return false;
    return defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
  }

  Future<void> dispose() async {
    await _onMessageSubscription?.cancel();
    await _tokenRefreshSubscription?.cancel();
  }
}
