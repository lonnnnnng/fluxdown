import 'dart:async';
import 'package:flutter/services.dart';

/// 作者: long。收件箱在 Flutter 就绪后消费，避免冷启动丢失分享；同一时刻只处理一个确认弹框。
class IncomingDownloads {
  static const channel = MethodChannel('dev.fluxdown.mobile/incoming');
  Timer? _timer;
  bool _busy = false;
  bool _polling = false;
  bool _dirty = false;
  bool _active = false;
  Timer? _retry;
  final _pending = <Map<String, String>>[];
  final _released = <String>{};
  Map<String, String>? _current;
  Iterable<String> Function() _taskSources = () => const [];
  String? _lastCleanup;
  bool _cleaning = false;
  final _deferred = <Map<String, String>>[];
  final _acknowledged = <String>{};
  Future<void> Function(Map<String, String>)? _receive;
  void Function()? _onChanged;
  bool _deferCurrent = false;
  List<Map<String, String>> get deferred => List.unmodifiable(_deferred);

  // 作者: long。Android 持久收件箱按 ID 发放租约；引擎重连或重新交付时不能重复处理活动项和待确认项。
  bool _isTracked(Map<String, String> item) {
    final id = item['id'];
    if (id == null) return false;
    bool matches(Map<String, String> existing) => existing['id'] == id;
    return _acknowledged.contains(id) ||
        _pending.any(matches) ||
        _deferred.any(matches) ||
        (_current != null && matches(_current!));
  }

  void deferCurrent() {
    _deferCurrent = true;
  }

  Future<void> processDeferred(Map<String, String> item) async {
    if (_busy || _receive == null) return;
    _deferred.remove(item);
    _pending.insert(0, item);
    _onChanged?.call();
    await _drain(_receive!);
  }

  Future<void> discardDeferred(Map<String, String> item) async {
    final id = item['id'];
    if (id != null) {
      await channel.invokeMethod<void>('acknowledge', {
        'ids': [id],
      });
    }
    _deferred.remove(item);
    if (item['source'] != null) _released.add(item['source']!);
    _onChanged?.call();
    await cleanup();
  }

  void start(
    Future<void> Function(Map<String, String>) receive, {
    Iterable<String> Function()? taskSources,
    void Function()? onChanged,
    bool signalDriven = false,
  }) {
    _receive = receive;
    _onChanged = onChanged;
    _taskSources = taskSources ?? () => const [];
    unawaited(cleanup());
    _active = true;
    Future<void> poll() async {
      if (!_active) return;
      if (_polling) {
        _dirty = true;
        return;
      }
      _polling = true;
      try {
        final pending = await channel.invokeListMethod<Object?>('take') ?? [];
        if (!_active) return;
        for (final item in pending) {
          final value = (item as Map).cast<String, String>();
          if (value['action'] != null) {
            await receive(value);
          } else if (_isTracked(value)) {
            continue;
          } else if (_pending.length < 200) {
            _pending.add(value);
          } else {
            // 作者: long。内存消费者满载时把记录留在可操作收件箱，不得释放或确认持久 native 任务。
            _deferred.add(value);
            _onChanged?.call();
          }
        }
        if (!_busy && _pending.isNotEmpty) unawaited(_drain(receive));
        unawaited(cleanup());
      } on MissingPluginException {
        stop();
      } on PlatformException {
        _retry ??= Timer(const Duration(seconds: 1), () {
          _retry = null;
          unawaited(poll());
        });
      } finally {
        _polling = false;
        if (_dirty && _active) {
          _dirty = false;
          unawaited(poll());
        }
      }
    }

    if (signalDriven) {
      // 作者: long。先订阅再领取冷启动草稿；take 期间再来分享时补领一次，避免丢失唤醒。
      channel.setMethodCallHandler((call) async {
        if (call.method == 'changed') await poll();
      });
      _timer = Timer.periodic(
        const Duration(minutes: 1),
        (_) => unawaited(poll()),
      );
      unawaited(poll());
    } else {
      _timer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => unawaited(poll()),
      );
    }
  }

  Future<void> _drain(
    Future<void> Function(Map<String, String>) receive,
  ) async {
    _busy = true;
    try {
      while (_pending.isNotEmpty && _timer != null) {
        _current = _pending.removeAt(0);
        _deferCurrent = false;
        try {
          await receive(_current!);
        } on Object {
          _deferCurrent = true;
        } finally {
          final source = _current?['source'];
          if (_deferCurrent) {
            _deferred.add(_current!);
          } else {
            if (source != null) _released.add(source);
            final id = _current?['id'];
            if (id != null) _acknowledged.add(id);
          }
          _current = null;
          _onChanged?.call();
          await cleanup();
        }
      }
    } finally {
      _busy = false;
    }
  }

  void stop() {
    _active = false;
    _retry?.cancel();
    channel.setMethodCallHandler(null);
    _timer?.cancel();
    _timer = null;
    final held = <Map<String, String>>[..._pending, ..._deferred];
    if (_current != null) held.add(_current!);
    final ids = held.map((item) => item['id']).whereType<String>().toList();
    _pending.clear();
    if (ids.isNotEmpty) {
      unawaited(
        channel.invokeMethod<void>('release', {'ids': ids}).catchError((_) {}),
      );
    }
    unawaited(cleanup());
  }

  Future<void> cleanup() async {
    if (_cleaning) return;
    final keep = {
      ..._taskSources(),
      ..._pending.map((item) => item['source']).whereType<String>(),
      ..._deferred.map((item) => item['source']).whereType<String>(),
      if (_current?['source'] != null) _current!['source']!,
    }.toList()..sort();
    final identity = keep.join('\u0000');
    if (_lastCleanup == identity &&
        _released.isEmpty &&
        _acknowledged.isEmpty) {
      return;
    }
    _cleaning = true;
    final released = _released.toList();
    try {
      final ids = _acknowledged.toList();
      if (ids.isNotEmpty) {
        await channel.invokeMethod<void>('acknowledge', {'ids': ids});
        _acknowledged.removeAll(ids);
      }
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
      if (_active) {
        _retry ??= Timer(const Duration(seconds: 1), () {
          _retry = null;
          unawaited(cleanup());
        });
      }
    } finally {
      _cleaning = false;
    }
  }
}
