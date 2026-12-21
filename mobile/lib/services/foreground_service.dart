import 'dart:async';

import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// 前台服务：备份期间保持进程存活（通知栏常驻显示进度），避免锁屏 / 切后台被系统冻结。
///
/// 实际上传逻辑运行在主 isolate，前台服务负责保活与展示进度；用户从最近任务划掉 App
/// 仍会中断备份，重新打开后从断点续传。
@pragma('vm:entry-point')
void foregroundTaskCallback() {
  FlutterForegroundTask.setTaskHandler(_KeepAliveTaskHandler());
}

class _KeepAliveTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}

class ForegroundService {
  static bool _initialized = false;
  static DateTime _lastUpdate = DateTime.fromMillisecondsSinceEpoch(0);

  static void init() {
    if (_initialized) return;
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'tunwell_backup',
        channelName: '照片备份',
        channelDescription: '备份照片和视频时在通知栏显示进度',
        onlyAlertOnce: true,
        showWhen: false,
      ),
      iosNotificationOptions: const IOSNotificationOptions(showNotification: false, playSound: false),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
        allowAutoRestart: false,
      ),
    );
    _initialized = true;
  }

  static Future<void> start(String text) async {
    init();
    try {
      final permission = await FlutterForegroundTask.checkNotificationPermission();
      if (permission != NotificationPermission.granted) {
        await FlutterForegroundTask.requestNotificationPermission();
      }
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.updateService(notificationTitle: 'Tunwell 正在备份', notificationText: text);
      } else {
        await FlutterForegroundTask.startService(
          serviceId: 256,
          serviceTypes: const [ForegroundServiceTypes.dataSync],
          notificationTitle: 'Tunwell 正在备份',
          notificationText: text,
          callback: foregroundTaskCallback,
        );
      }
      _lastUpdate = DateTime.now();
    } catch (_) {
      // 通知权限被拒或系统限制时降级为普通前台备份，不阻塞上传
    }
  }

  /// 更新通知栏进度（节流：最多 2 秒一次）
  static void update(String text, {bool force = false}) {
    final now = DateTime.now();
    if (!force && now.difference(_lastUpdate).inMilliseconds < 2000) return;
    _lastUpdate = now;
    unawaited(() async {
      try {
        if (await FlutterForegroundTask.isRunningService) {
          await FlutterForegroundTask.updateService(notificationTitle: 'Tunwell 正在备份', notificationText: text);
        }
      } catch (_) {
        /* ignore */
      }
    }());
  }

  static Future<void> stop() async {
    try {
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.stopService();
      }
    } catch (_) {
      /* ignore */
    }
  }
}
