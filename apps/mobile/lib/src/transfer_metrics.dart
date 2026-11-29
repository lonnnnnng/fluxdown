import 'dart:async';

class DownloadSpeedLimiter {
  static int Function(int bytes)? reserveTotal;
  static int totalBytesPerSecond = 0;
  static int _configuredTotal = 0;
  static int _legacyTorrents = 0;
  static void Function(int)? _legacyLimit;
  static void Function(int)? _nativeLimit;
  static double _totalAvailable = 0;
  static final Stopwatch _totalClock = Stopwatch()..start();
  static int _totalUpdated = 0;
  static void configureTotal(
    int bytesPerSecond, {
    int Function(int)? consume,
    void Function(int)? updateNative,
  }) {
    _configuredTotal = bytesPerSecond;
    reserveTotal = consume;
    _nativeLimit = updateNative;
    _refreshTotal();
  }

  static void _refreshTotal() {
    // 作者: long。旧 libtorrent 只能限制整个 session；兼容路径独占半份预算，剩余任务共用另一半，避免混合队列突破总上限。
    totalBytesPerSecond = _legacyTorrents > 0
        ? (_configuredTotal / 2).ceil()
        : _configuredTotal;
    _nativeLimit?.call(totalBytesPerSecond);
    _legacyLimit?.call(
      _configuredTotal <= 0
          ? 0
          : (_configuredTotal - totalBytesPerSecond).clamp(1, _configuredTotal),
    );
    _totalAvailable = 0;
    _totalUpdated = _totalClock.elapsedMicroseconds;
  }

  static void beginLegacyTorrent(void Function(int) setter) {
    _legacyTorrents++;
    _legacyLimit = setter;
    _refreshTotal();
  }

  static void endLegacyTorrent() {
    _legacyTorrents = (_legacyTorrents - 1).clamp(0, 30);
    if (_legacyTorrents == 0) _legacyLimit = null;
    _refreshTotal();
  }

  static int _consumeTotal(int bytes) {
    if (totalBytesPerSecond <= 0) return bytes;
    final native = reserveTotal;
    if (native != null) return native(bytes);
    final now = _totalClock.elapsedMicroseconds;
    _totalAvailable =
        (_totalAvailable +
                (now - _totalUpdated) * totalBytesPerSecond / 1000000)
            .clamp(0, totalBytesPerSecond / 10);
    _totalUpdated = now;
    final granted = bytes.clamp(0, _totalAvailable.floor());
    _totalAvailable -= granted;
    return granted;
  }

  DownloadSpeedLimiter.fromKbps(int kilobytesPerSecond)
    : bytesPerSecond = kilobytesPerSecond <= 0 ? 0 : kilobytesPerSecond * 1024;

  final int bytesPerSecond;
  final Stopwatch _stopwatch = Stopwatch()..start();
  var _transferredBytes = 0;
  Future<void> _scheduledDelay = Future.value();

  bool get enabled => bytesPerSecond > 0;

  Future<void> throttle(int byteCount, {bool Function()? isCancelled}) async {
    await Future.wait([
      _throttleTotal(byteCount, isCancelled),
      _throttleTask(byteCount, isCancelled),
    ]);
  }

  Future<void> _throttleTotal(int bytes, bool Function()? isCancelled) async {
    while (bytes > 0 && isCancelled?.call() != true) {
      bytes -= _consumeTotal(bytes);
      if (bytes > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }
  }

  Future<void> _throttleTask(
    int byteCount,
    bool Function()? isCancelled,
  ) async {
    if (!enabled || byteCount <= 0) {
      return Future.value();
    }

    _scheduledDelay = _scheduledDelay.then((_) async {
      _transferredBytes += byteCount;
      while (isCancelled?.call() != true) {
        final expectedMicroseconds =
            (_transferredBytes * Duration.microsecondsPerSecond) ~/
            bytesPerSecond;
        final remainingMicroseconds =
            expectedMicroseconds - _stopwatch.elapsedMicroseconds;
        if (remainingMicroseconds <= 0) {
          return;
        }

        // 作者: long
        // 低速限速可能产生数秒等待，拆成短时间片后暂停请求无需等完整延迟结束。
        await Future<void>.delayed(
          Duration(microseconds: remainingMicroseconds.clamp(1, 50000).toInt()),
        );
      }
    });
    return _scheduledDelay;
  }
}

class TransferSpeedSampler {
  TransferSpeedSampler({int initialBytes = 0, DateTime? now})
    : _lastBytes = initialBytes,
      _lastSampleAt = now ?? DateTime.now();

  int _lastBytes;
  DateTime _lastSampleAt;
  int _lastSpeedBytesPerSecond = 0;

  int sample(int totalBytes, {DateTime? now}) {
    final sampleAt = now ?? DateTime.now();
    final elapsedMs = sampleAt.difference(_lastSampleAt).inMilliseconds;
    final byteDelta = totalBytes - _lastBytes;
    if (elapsedMs <= 0) {
      return _lastSpeedBytesPerSecond;
    }
    if (byteDelta <= 0) {
      if (elapsedMs >= 1500) {
        _lastSpeedBytesPerSecond = 0;
        _lastSampleAt = sampleAt;
      }
      return _lastSpeedBytesPerSecond;
    }

    _lastSpeedBytesPerSecond = (byteDelta * 1000 / elapsedMs).round();
    _lastBytes = totalBytes;
    _lastSampleAt = sampleAt;
    return _lastSpeedBytesPerSecond;
  }
}
