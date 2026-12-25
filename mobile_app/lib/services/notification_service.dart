import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

class NotificationService {
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static bool _initialized = false;

  static Future<void> init() async {
    if (_initialized || kIsWeb || !Platform.isAndroid) return;
    try {
      const android = AndroidInitializationSettings('@mipmap/ic_launcher');
      const settings = InitializationSettings(android: android);
      await _plugin.initialize(settings);
      _initialized = true;
    } catch (_) {}
  }

  static Future<void> showDownloadProgress({
    required int id,
    required String title,
    required String body,
    required int progress,
    int max = 100,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return;
    await init();
    try {
      final android = AndroidNotificationDetails(
        'node_cloud_downloads',
        'Downloads',
        channelDescription: 'Download progress notifications',
        importance: Importance.low,
        priority: Priority.low,
        onlyAlertOnce: true,
        ongoing: true,
        showProgress: true,
        maxProgress: max,
        progress: progress.clamp(0, max),
      );
      await _plugin.show(
        id,
        title,
        body,
        NotificationDetails(android: android),
      );
    } catch (_) {}
  }

  static Future<void> showDownloadDone({
    required int id,
    required String title,
    required String body,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return;
    await init();
    try {
      const android = AndroidNotificationDetails(
        'node_cloud_downloads',
        'Downloads',
        channelDescription: 'Download progress notifications',
        importance: Importance.defaultImportance,
        priority: Priority.defaultPriority,
      );
      await _plugin.show(
        id,
        title,
        body,
        const NotificationDetails(android: android),
      );
    } catch (_) {}
  }
}
