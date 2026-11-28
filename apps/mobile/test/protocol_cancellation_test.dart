import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/mobile_downloader.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final protocol in ['ftp', 'sftp']) {
    test('$protocol stalled handshake closes on pause', () async {
      final directory = await Directory.systemTemp.createTemp(
        'fluxdown-cancel-',
      );
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final connected = Completer<void>();
      final sockets = <Socket>[];
      final subscription = server.listen((socket) {
        sockets.add(socket);
        connected.complete();
      });
      final task = DownloadTask.create(
        source: '$protocol://user:password@127.0.0.1:${server.port}/file.bin',
        outputFolder: directory.path,
      );
      final runner = MobileDownloadRunner();
      try {
        final run = runner.download(task, onProgress: (_) {});
        final assertion = expectLater(
          run.timeout(const Duration(seconds: 3)),
          throwsA(isA<DownloadCancelled>()),
        );
        await connected.future.timeout(const Duration(seconds: 2));
        runner.cancel(task.id);
        await assertion;
        expect(await File('${directory.path}/file.bin').exists(), isFalse);
      } finally {
        for (final socket in sockets) {
          socket.destroy();
        }
        await subscription.cancel();
        await server.close();
        await directory.delete(recursive: true);
      }
    });
  }
}
