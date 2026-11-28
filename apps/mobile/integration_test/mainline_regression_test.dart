import 'package:integration_test/integration_test.dart';
import '../test/support/native_queue_regressions.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  nativeQueueRegressions();
}
