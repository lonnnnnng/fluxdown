import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import '../test/support/edit_schedule_probe.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'real Android scheduled HTTP and edited source',
    (tester) => verifyEditedScheduledDownload(FluxDownCoreFfi.open()),
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
