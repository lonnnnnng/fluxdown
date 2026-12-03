import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import 'support/hls_completion_probe.dart';

void main() {
  const library = String.fromEnvironment('FLUXDOWN_FFI_TEST_LIBRARY');
  test(
    'HLS 完整下载排除关键帧轨和未结束的播放列表',
    () => verifyCompleteHls(FluxDownCoreFfi.open(libraryPath: library)),
    skip: library.isEmpty,
  );
}
