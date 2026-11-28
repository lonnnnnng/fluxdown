import 'dart:async';

class ConnectionGuard {
  ConnectionGuard(bool Function() isCancelled) {
    _timer = Timer.periodic(const Duration(milliseconds: 25), (_) {
      if (isCancelled()) close();
    });
  }
  late final Timer _timer;
  final _closed = Completer<void>();
  final _closers = <void Function()>[];

  void own(void Function() close) {
    if (_closed.isCompleted) {
      close();
    } else {
      _closers.add(close);
    }
  }

  Future<T> wait<T>(Future<T> future, {void Function(T)? disposeLate}) {
    // 作者: long。取消时关闭真实连接并释放等待；DNS/TCP 迟到结果也必须关闭，不能继续认证或写盘。
    final observed = future.then((value) {
      if (_closed.isCompleted) {
        disposeLate?.call(value);
        throw StateError('连接已取消');
      }
      return value;
    });
    return Future.any<T>([
      observed,
      _closed.future.then<T>((_) => throw StateError('连接已取消')),
    ]).timeout(
      const Duration(seconds: 30),
      onTimeout: () {
        close();
        throw TimeoutException('连接或响应等待超时');
      },
    );
  }

  void close() {
    if (_closed.isCompleted) return;
    _timer.cancel();
    _closed.complete();
    for (final close in _closers) {
      close();
    }
    _closers.clear();
  }
}
