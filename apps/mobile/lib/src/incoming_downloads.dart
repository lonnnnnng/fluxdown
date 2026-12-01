import 'dart:async';
import 'package:flutter/services.dart';

/// 作者: long。收件箱在 Flutter 就绪后消费，避免冷启动丢失分享；同一时刻只处理一个确认弹框。
class IncomingDownloads {
  static const channel = MethodChannel('dev.fluxdown.mobile/incoming');
  Timer? _timer;
  bool _busy = false;
  bool _polling = false;
  final _pending = <Map<String, String>>[];
  final _released = <String>{};
  Map<String, String>? _current;
  Iterable<String> Function() _taskSources = () => const [];
  String? _lastCleanup;
  bool _cleaning = false;
  void start(
    Future<void> Function(Map<String, String>) receive, {
    Iterable<String> Function()? taskSources,
  }) {
    _taskSources = taskSources ?? () => const [];
    unawaited(cleanup());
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
          } else if (value['source'] != null) {
            _released.add(value['source']!);
          }
        }
        if (!_busy && _pending.isNotEmpty) unawaited(_drain(receive));
        unawaited(cleanup());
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
        _current = _pending.removeAt(0);
        try {
          await receive(_current!);
        } finally {
          final source = _current?['source'];
          if (source != null) _released.add(source);
          _current = null;
          await cleanup();
        }
      }
    } finally {
      _busy = false;
    }
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _released.addAll(
      _pending.map((item) => item['source']).whereType<String>(),
    );
    _pending.clear();
    unawaited(cleanup());
  }

  Future<void> cleanup() async {
    if (_cleaning) return;
    final keep = {
      ..._taskSources(),
      ..._pending.map((item) => item['source']).whereType<String>(),
      if (_current?['source'] != null) _current!['source']!,
    }.toList()..sort();
    final identity = keep.join('\u0000');
    if (_lastCleanup == identity && _released.isEmpty) return;
    _cleaning = true;
    final released = _released.toList();
    try {
      await channel.invokeMethod<void>('cleanup', {
        'keep': keep,
        'released': released,
      });
      _released.removeAll(released);
      _lastCleanup = identity;
    } on MissingPluginException {
      _lastCleanup = identity;
    } on PlatformException {
      // 作者: long。导入忙或存储暂不可用时保留释放清单，下轮重试，不能误删仍有任务引用的种子。
    } finally {
      _cleaning = false;
    }
  }
}
