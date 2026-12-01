import 'mobile_background_service.dart';

class DownloadRunTracker {
  DownloadRunTracker(this.service);
  final MobileBackgroundService service;
  int _active = 0;
  Future<void> _lifecycle = Future.value();
  bool get isActive => _active > 0;

  Future<T> run<T>(Future<T> Function() start, {int runningTasks = 0}) async {
    _active++;
    if (_active == 1) {
      _lifecycle = _lifecycle.then(
        (_) => service.start(runningTasks: runningTasks),
      );
    }
    try {
      // 作者: long。先确认前台服务再启动任务；快速暂停继续的后继 Future 也属于本次追踪。
      await _lifecycle;
      return await start();
    } finally {
      _active--;
      if (_active == 0) {
        _lifecycle = _lifecycle.catchError((Object _) {}).then((_) async {
          if (_active == 0) await service.stop();
        });
        await _lifecycle;
      }
    }
  }
}
