import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import '../test/http_integrity_test.dart' as integrity;
import '../test/protocol_cancellation_test.dart' as cancellation;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // 作者: long。设备端本地真实 socket 和临时目录验证回退下载器，不读写用户默认队列。
  group('device HTTP integrity', integrity.main);
  group('device protocol cancellation', cancellation.main);
}
