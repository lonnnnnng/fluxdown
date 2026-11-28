import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:fluxdown_mobile/src/hls_ts_remuxer.dart';
import '../test/output_safety_regression_test.dart' as output;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  group('device output hardening', output.main);
  const base = String.fromEnvironment('FLUXDOWN_FIXTURE_BASE');
  for (final name in ['multi-audio', 'truncated']) {
    test('device rejects $name TS without replacing an existing MP4', () async {
      expect(base, isNotEmpty);
      final directory = await Directory.systemTemp.createTemp(
        'fluxdown-media-reject-',
      );
      final client = HttpClient();
      try {
        final response = await (await client.getUrl(
          Uri.parse('$base/$name.ts'),
        )).close();
        expect(response.statusCode, 200);
        final source = File('${directory.path}/source.ts');
        await response.pipe(source.openWrite());
        final target = File('${directory.path}/keep.mp4');
        await target.writeAsString('KEEP');
        // 作者: long。通过实际 isolate 和磁盘产物验收，不能只在主机断言错误类型。
        await expectLater(
          remuxTsFileToFragmentedMp4(sourceTs: source, outputMp4: target),
          throwsA(isA<TsRemuxInvalid>()),
        );
        expect(await target.readAsString(), 'KEEP');
        expect(await source.length(), greaterThan(0));
        expect(
          await directory.list().where((entry) => entry is Directory).isEmpty,
          isTrue,
        );
      } finally {
        client.close(force: true);
        await directory.delete(recursive: true);
      }
    });
  }
}
