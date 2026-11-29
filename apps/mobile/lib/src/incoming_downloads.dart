import 'dart:async';
import 'package:flutter/services.dart';

/// 作者: long。收件箱在 Flutter 就绪后消费，避免冷启动丢失分享；同一时刻只处理一个确认弹框。
class IncomingDownloads {
  static const channel = MethodChannel('dev.fluxdown.mobile/incoming');
  Timer? _timer;
  bool _busy = false;
  bool _polling = false;
  final _pending = <Map<String, String>>[];
  void start(Future<void> Function(Map<String, String>) receive) {
    _timer = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (_polling) return;
      _polling = true;
      try {
        final pending = await channel.invokeListMethod<Object?>('take') ?? [];
        for (final item in pending) {
          final value = (item as Map).cast<String, String>();
          if (value['action'] != null) {
            await receive(value);
          } else if (_pending.length < 200) {
            _pending.add(value);
          }
        }
        if (!_busy && _pending.isNotEmpty) unawaited(_drain(receive));
      } on MissingPluginException {
        stop();
      } on PlatformException {
        // 作者: long。通道暂不可用时保留下一次轮询，不把后台回调异常传播到 UI 事件循环。
      } finally {
        _polling = false;
      }
    });
  }

  Future<void> _drain(
    Future<void> Function(Map<String, String>) receive,
  ) async {
    _busy = true;
    try {
      while (_pending.isNotEmpty && _timer != null) {
        await receive(_pending.removeAt(0));
      }
    } finally {
      _busy = false;
    }
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _pending.clear();
  }
}
