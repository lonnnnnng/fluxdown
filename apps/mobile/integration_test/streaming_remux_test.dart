import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:fluxdown_mobile/src/hls_ts_remuxer.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const base = String.fromEnvironment('FLUXDOWN_FIXTURE_BASE');
  testWidgets(
    'device Dart remux exceeds 64 MiB and cancels without losing input',
    (tester) async {
      expect(base, isNotEmpty, reason: '真实媒体验证必须提供 fixture 服务');
      final directory = await Directory.systemTemp.createTemp(
        'fluxdown-large-remux-',
      );
      final client = HttpClient();
      try {
        final source = File('${directory.path}/source.ts');
        final request = await client.getUrl(Uri.parse('$base/large.ts'));
        final response = await request.close();
        expect(response.statusCode, 200);
        await response.pipe(source.openWrite());
        expect(await source.length(), greaterThan(64 * 1024 * 1024));
        final output = File('${directory.path}/output.mp4');
        final watch = Stopwatch()..start();
        final bytes = await remuxTsFileToFragmentedMp4(
          sourceTs: source,
          outputMp4: output,
        );
        expect(bytes, await output.length());
        expect(bytes, greaterThan(10000));
        // 作者: long。回传真实成品供主机完整解码，不能把仅有 MP4 文件头当作播放验收。
        final upload = await client.postUrl(
          Uri.parse('$base/evidence/dart-large-remux.mp4'),
        );
        upload.contentLength = bytes;
        await upload.addStream(output.openRead());
        final uploaded = await upload.close();
        expect(uploaded.statusCode, 200);
        await uploaded.drain<void>();
      // ignore: avoid_print
      print(
          'DART_REMUX_DEVICE input=${await source.length()} output=$bytes elapsed_ms=${watch.elapsedMilliseconds} max_rss=${ProcessInfo.maxRss}',
        );
        final cancelled = File('${directory.path}/cancelled.mp4');
        await cancelled.writeAsString('KEEP');
        final cancelWatch = Stopwatch()..start();
        await expectLater(
          remuxTsFileToFragmentedMp4(
            sourceTs: source,
            outputMp4: cancelled,
            isCancelled: () => cancelWatch.elapsedMilliseconds > 100,
          ),
          throwsA(isA<TsRemuxCancelled>()),
        );
        expect(cancelWatch.elapsed, lessThan(const Duration(seconds: 5)));
        expect(await cancelled.readAsString(), 'KEEP');
        expect(await source.exists(), isTrue);
        expect(
          await directory.list().where((file) => file is Directory).isEmpty,
          isTrue,
        );
      } finally {
        client.close(force: true);
        await directory.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
