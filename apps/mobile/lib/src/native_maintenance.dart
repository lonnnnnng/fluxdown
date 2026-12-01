import 'dart:isolate';
import 'ffi/fluxdown_ffi.dart';

Future<Map<String, Object?>> nativeMaintenance(
  String? library,
  String path,
  Map<String, Object?> payload,
) {
  // 作者: long。目录遍历和队列序列化运行在独立 isolate，不能用同步 FFI 阻塞弹框和滚动。
  return Isolate.run(
    () => FluxDownCoreFfi.open(
      libraryPath: library,
    ).queueMaintenance(path, payload),
  );
}
