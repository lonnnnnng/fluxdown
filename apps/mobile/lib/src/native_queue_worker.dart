import 'dart:async';
import 'dart:isolate';
import 'ffi/fluxdown_ffi.dart';

class NativeQueueWorker {
  NativeQueueWorker(this.libraryPath);
  final String? libraryPath;
  Future<SendPort>? _port;
  ReceivePort? _receive;
  Isolate? _isolate;
  final _pending = <int, Completer<Object?>>{};
  int _next = 0;

  Future<SendPort> _start() async {
    final ready = Completer<SendPort>();
    final receive = _receive = ReceivePort();
    receive.listen((message) {
      if (message is SendPort) {
        ready.complete(message);
        return;
      }
      final reply = message as List;
      final pending = _pending.remove(reply[0]);
      if (reply[1] == null) {
        pending?.complete(reply[2]);
      } else {
        pending?.completeError(FluxDownCoreException(reply[1] as String));
      }
    });
    _isolate = await Isolate.spawn(_serve, (receive.sendPort, libraryPath));
    return ready.future;
  }

  Future<Object?> call(String method, String path, String? cursor) async {
    final port = await (_port ??= _start());
    final id = _next++;
    final result = Completer<Object?>();
    _pending[id] = result;
    port.send([id, method, path, cursor]);
    return result.future;
  }

  void close() {
    _isolate?.kill(priority: Isolate.immediate);
    _receive?.close();
    _isolate = null;
    _receive = null;
    _port = null;
    for (final pending in _pending.values) {
      pending.completeError(const FluxDownCoreException('队列读取已停止'));
    }
    _pending.clear();
  }
}

void _serve((SendPort, String?) arguments) {
  final (reply, library) = arguments;
  final receive = ReceivePort();
  reply.send(receive.sendPort);
  FluxDownCoreFfi? core;
  receive.listen((message) {
    final request = message as List;
    try {
      core ??= FluxDownCoreFfi.open(libraryPath: library);
      // 作者: long。持久 worker 负责同步 FFI 和 JSON 解码，每轮不再创建 isolate，也不阻塞 Flutter 帧。
      final result = request[1] == 'delta'
          ? core!.queueDelta(request[2] as String, request[3] as String?)
          : core!.queueList(request[2] as String);
      reply.send([request[0], null, result]);
    } catch (error) {
      reply.send([request[0], error.toString(), null]);
    }
  });
}
