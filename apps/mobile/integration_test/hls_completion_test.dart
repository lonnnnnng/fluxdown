import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import '../test/support/hls_completion_probe.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'HLS 完整下载排除关键帧轨和未结束的播放列表',
    (_) => verifyCompleteHls(FluxDownCoreFfi.open()),
  );
}
