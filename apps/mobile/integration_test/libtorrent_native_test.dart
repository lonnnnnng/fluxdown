import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:libtorrent_flutter/libtorrent_flutter.dart';
import 'package:pointycastle/digests/sha256.dart';

const fixtureBase = String.fromEnvironment('FLUXDOWN_LIBTORRENT_FIXTURE');

Future<void> waitUntil(bool Function() ready, String label) async {
  final deadline = DateTime.now().add(const Duration(seconds: 90));
  while (!ready()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('Timed out: $label');
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final magnet in [false, true]) {
    test(
      '${magnet ? 'Magnet' : 'Torrent'} native metadata selection pause resume hash',
      () async {
        expect(
          fixtureBase,
          isNotEmpty,
          reason: 'Provide FLUXDOWN_LIBTORRENT_FIXTURE',
        );
        final response = await http.get(Uri.parse('$fixtureBase/config'));
        expect(response.statusCode, 200);
        final config = jsonDecode(response.body) as Map<String, dynamic>;
        final directory = await Directory.systemTemp.createTemp(
          'fluxdown-libtorrent-16kb-',
        );
        int? id;
        // 作者: long
        // 直接进入被替换的 C++ 库，不能用默认 Rust 队列的成功替代桥接库 ABI 与下载验证。
        await LibtorrentFlutter.init(
          fetchTrackers: false,
          defaultSavePath: directory.path,
          listenInterface: '0.0.0.0:0',
          pollInterval: const Duration(milliseconds: 100),
        );
        final engine = LibtorrentFlutter.instance;
        try {
          expect(engine.libraryVersion, startsWith('2.0.11'));
          if (magnet) {
            id = engine.addMagnet(
              config['magnet'] as String,
              directory.path,
              true,
            );
          } else {
            final torrent = await http.get(
              Uri.parse(config['torrentUrl'] as String),
            );
            expect(torrent.statusCode, 200);
            final file = File('${directory.path}/input.torrent');
            await file.writeAsBytes(torrent.bodyBytes);
            id = engine.addTorrentFile(file.path, directory.path, true);
          }
          final torrentId = id;
          await waitUntil(
            () => engine.getFiles(torrentId).length == 2,
            'metadata',
          );
          await waitUntil(
            () => engine.torrents[torrentId]?.isPaused == true,
            'metadata-only pause',
          );
          final files = engine.getFiles(torrentId);
          final selected = files.singleWhere(
            (file) => file.path.endsWith('/a-selected.bin'),
          );
          final skipped = files.singleWhere(
            (file) => file.path.endsWith('/b-skipped.bin'),
          );
          expect(selected.size, config['size']);
          engine.setFilePriorities(torrentId, [
            for (final file in files) file.index == selected.index ? 4 : 0,
          ]);
          engine.resumeTorrent(torrentId);
          await waitUntil(
            () => (engine.torrents[torrentId]?.totalDone ?? 0) > 0,
            'first bytes',
          );
          expect(
            engine.torrents[torrentId]!.totalDone,
            lessThan(selected.size),
          );
          engine.pauseTorrent(torrentId);
          await waitUntil(
            () => engine.torrents[torrentId]?.isPaused == true,
            'pause',
          );
          await Future<void>.delayed(const Duration(seconds: 1));
          final pausedBytes = engine.torrents[torrentId]!.totalDone;
          await Future<void>.delayed(const Duration(seconds: 1));
          expect(engine.torrents[torrentId]!.totalDone, pausedBytes);
          engine.resumeTorrent(torrentId);
          await waitUntil(
            () => engine.torrents[torrentId]?.isFinished == true,
            'completion',
          );
          final output = File('${directory.path}/${selected.path}');
          final bytes = await output.readAsBytes();
          expect(bytes.length, selected.size);
          final digest = SHA256Digest()
              .process(Uint8List.fromList(bytes))
              .map((value) => value.toRadixString(16).padLeft(2, '0'))
              .join();
          expect(digest, config['sha256']);
          final skippedFile = File('${directory.path}/${skipped.path}');
          expect(
            await skippedFile.exists() ? await skippedFile.length() : 0,
            0,
          );
          // ignore: avoid_print
          print(
            '${magnet ? 'Magnet' : 'Torrent'} libtorrent=${engine.libraryVersion} bytes=${bytes.length} sha256=$digest pausedAt=$pausedBytes',
          );
        } finally {
          if (id != null) engine.removeTorrent(id);
          await engine.dispose();
          await directory.delete(recursive: true);
        }
      },
      timeout: const Timeout(Duration(minutes: 4)),
    );
  }
}
