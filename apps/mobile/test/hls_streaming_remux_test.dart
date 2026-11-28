import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/hls_ts_remuxer.dart';

void main() {
  var mediaToolsAvailable = true;
  try {
    for (final command in ['ffmpeg', 'ffprobe']) {
      mediaToolsAvailable &=
          Process.runSync(command, ['-version']).exitCode == 0;
    }
  } on ProcessException {
    mediaToolsAvailable = false;
  }
  group(
    'real media remux',
    () {
      late Directory directory;
      setUp(() async {
        directory = await Directory.systemTemp.createTemp(
          'fluxdown-remux-test-',
        );
      });
      tearDown(() async {
        await directory.delete(recursive: true);
      });

      Future<File> fixture(
        String name, {
        int seconds = 3,
        bool audio = true,
        bool large = false,
        bool multipleAudio = false,
      }) async {
        final source = File('${directory.path}/$name.ts');
        final process = await Process.run('ffmpeg', [
          '-hide_banner',
          '-loglevel',
          'error',
          '-f',
          'lavfi',
          '-i',
          'testsrc2=size=160x90:rate=30',
          if (audio) ...[
            '-f',
            'lavfi',
            '-i',
            'sine=frequency=440:sample_rate=44100',
          ],
          '-t',
          '$seconds',
          if (multipleAudio) ...['-map', '0:v', '-map', '1:a', '-map', '1:a'],
          '-c:v',
          'libx264',
          '-preset',
          'ultrafast',
          '-x264-params',
          'bframes=2:keyint=30',
          if (audio) ...['-c:a', 'aac', '-b:a', '64k'],
          if (large) ...['-muxrate', '10000000'],
          '-f',
          'mpegts',
          source.path,
        ]);
        expect(process.exitCode, 0, reason: '${process.stderr}');
        return source;
      }

      Future<List<dynamic>> packets(File file) async {
        final result = await Process.run('ffprobe', [
          '-v',
          'error',
          '-show_packets',
          '-show_data_hash',
          'sha256',
          '-show_entries',
          'packet=stream_index,pts,dts,duration,data_hash',
          '-of',
          'json',
          file.path,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return (jsonDecode(result.stdout as String) as Map)['packets'] as List;
      }

      Future<void> verify(
        File source,
        File output, {
        required bool audio,
      }) async {
        // 作者: long。全量解码检验 B 帧时间轴，逐帧 PCM/画面摘要比较内容，不能仅凭 MP4 文件头判定成功。
        for (final stream in ['0:v:0', if (audio) '0:a:0']) {
          Future<List<String>> hashes(File file) async {
            final result = await Process.run('ffmpeg', [
              '-v',
              'error',
              '-i',
              file.path,
              '-map',
              stream,
              if (stream == '0:v:0') ...['-fps_mode', 'passthrough'],
              '-f',
              'framemd5',
              '-',
            ]);
            expect(result.exitCode, 0, reason: '${result.stderr}');
            expect(result.stderr, isEmpty);
            return (result.stdout as String)
                .split('\n')
                .where((line) => line.isNotEmpty && !line.startsWith('#'))
                .map((line) => line.split(',').last.trim())
                .toList();
          }

          expect(await hashes(output), await hashes(source));
        }
        final encoded = await packets(output);
        final video = encoded
            .where((packet) => packet['stream_index'] == 0)
            .toList();
        expect(video.any((packet) => packet['pts'] != packet['dts']), isTrue);
        expect(
          await directory
              .list()
              .where((entry) => entry.path.contains('.fluxdown-remux-'))
              .isEmpty,
          isTrue,
        );
      }

      for (final audio in [true, false]) {
        test(
          'streaming remux preserves B frames and ${audio ? 'AAC' : 'video only'}',
          () async {
            final source = await fixture('source', audio: audio);
            final output = File('${directory.path}/output.mp4');
            final bytes = await remuxTsFileToFragmentedMp4(
              sourceTs: source,
              outputMp4: output,
            );
            expect(bytes, await output.length());
            await verify(source, output, audio: audio);
          },
        );
      }

      test('multiple AAC tracks fail without publishing a mixed MP4', () async {
        final source = await fixture('multi-audio', multipleAudio: true);
        final output = File('${directory.path}/output.mp4');
        await output.writeAsString('KEEP');
        await expectLater(
          remuxTsFileToFragmentedMp4(sourceTs: source, outputMp4: output),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'message',
              contains('多音轨'),
            ),
          ),
        );
        expect(await output.readAsString(), 'KEEP');
        expect(await source.length(), greaterThan(0));
      });

      for (final corruption in ['tail', 'transport-error']) {
        test('$corruption fails without publishing a damaged MP4', () async {
          final source = await fixture('damaged');
          final bytes = await source.readAsBytes();
          if (corruption == 'transport-error') bytes[1] |= 0x80;
          await source.writeAsBytes(
            corruption == 'tail' ? bytes.sublist(0, bytes.length - 7) : bytes,
          );
          final output = File('${directory.path}/output.mp4');
          await output.writeAsString('KEEP');
          await expectLater(
            remuxTsFileToFragmentedMp4(sourceTs: source, outputMp4: output),
            throwsA(isA<FormatException>()),
          );
          expect(await output.readAsString(), 'KEEP');
        });
      }

      test(
        'more than 64 MiB and multiple sort runs preserve audio/video',
        () async {
          final source = await fixture('large', seconds: 60, large: true);
          expect(await source.length(), greaterThan(64 * 1024 * 1024));
          final output = File('${directory.path}/output.mp4');
          await remuxTsFileToFragmentedMp4(sourceTs: source, outputMp4: output);
          await verify(source, output, audio: true);
        },
        timeout: const Timeout(Duration(minutes: 2)),
      );

      test('out-of-order PES samples produce the same ordered MP4', () async {
        final source = await fixture('ordered');
        final bytes = await source.readAsBytes();
        final packets = <Uint8List>[];
        final mediaPids = <int>{};
        int pid(Uint8List packet) => ((packet[1] & 31) << 8) | packet[2];
        for (var offset = 0; offset + 188 <= bytes.length; offset += 188) {
          final packet = Uint8List.sublistView(bytes, offset, offset + 188);
          packets.add(packet);
          final control = (packet[3] >> 4) & 3;
          final payload = 4 + (control == 3 ? 1 + packet[4] : 0);
          if (control != 0 &&
              control != 2 &&
              payload + 3 < 188 &&
              (packet[1] & 64) != 0 &&
              packet[payload] == 0 &&
              packet[payload + 1] == 0 &&
              packet[payload + 2] == 1) {
            mediaPids.add(pid(packet));
          }
        }
        final shuffled = BytesBuilder(copy: false);
        for (final packet in packets.where(
          (packet) => !mediaPids.contains(pid(packet)),
        )) {
          shuffled.add(packet);
        }
        // 作者: long。完整 PES 逆序但保留包内顺序，验证外排恢复旧解析器的按 DTS/PTS 排序行为。
        for (final mediaPid in mediaPids) {
          final groups = <BytesBuilder>[];
          for (final packet in packets.where(
            (packet) => pid(packet) == mediaPid,
          )) {
            if ((packet[1] & 64) != 0) groups.add(BytesBuilder(copy: false));
            groups.last.add(packet);
          }
          for (final group in groups.reversed) {
            shuffled.add(group.takeBytes());
          }
        }
        final reversed = File('${directory.path}/reversed.ts');
        await reversed.writeAsBytes(shuffled.takeBytes());
        final originalMp4 = File('${directory.path}/ordered.mp4');
        final reversedMp4 = File('${directory.path}/reversed.mp4');
        await remuxTsFileToFragmentedMp4(
          sourceTs: source,
          outputMp4: originalMp4,
        );
        await remuxTsFileToFragmentedMp4(
          sourceTs: reversed,
          outputMp4: reversedMp4,
        );
        expect(
          await reversedMp4.readAsBytes(),
          await originalMp4.readAsBytes(),
        );
      });

      test(
        'cancellation during parsing leaves source and previous target intact',
        () async {
          final source = await fixture('cancel', seconds: 60, large: true);
          final output = File('${directory.path}/output.mp4');
          await output.writeAsString('KEEP');
          final watch = Stopwatch()..start();
          await expectLater(
            remuxTsFileToFragmentedMp4(
              sourceTs: source,
              outputMp4: output,
              isCancelled: () => watch.elapsedMilliseconds > 75,
            ),
            throwsA(isA<TsRemuxCancelled>()),
          );
          expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
          expect(await output.readAsString(), 'KEEP');
          expect(await source.length(), greaterThan(64 * 1024 * 1024));
          expect(
            await directory
                .list()
                .where((entry) => entry.path.contains('.fluxdown-remux-'))
                .isEmpty,
            isTrue,
          );
        },
        timeout: const Timeout(Duration(minutes: 2)),
      );

      test('missing source cleans its already-created spool', () async {
        final output = File('${directory.path}/output.mp4');
        await expectLater(
          remuxTsFileToFragmentedMp4(
            sourceTs: File('${directory.path}/missing.ts'),
            outputMp4: output,
          ),
          throwsA(isA<FormatException>()),
        );
        expect(await directory.list().isEmpty, isTrue);
      });

      for (final phase in ['merge', 'output']) {
        test(
          'cancellation during $phase closes files and preserves target',
          () async {
            final source = await fixture('phase', seconds: 300);
            final sampleCount = (await packets(source)).length;
            final firstMergeIndex = (sampleCount + 2047) ~/ 2048;
            final output = File('${directory.path}/target.mp4');
            await output.writeAsString('KEEP');
            var reached = false;
            bool cancel() {
              for (final work in directory.listSync().whereType<Directory>()) {
                if (!work.path.contains('.fluxdown-remux-')) continue;
                reached |= phase == 'output'
                    ? File('${work.path}/output.mp4').existsSync()
                    : work.listSync().any((entry) {
                        final match = RegExp(
                          r'index-(\d+)$',
                        ).firstMatch(entry.path);
                        return match != null &&
                            int.parse(match[1]!) >= firstMergeIndex;
                      });
              }
              return reached;
            }

            await expectLater(
              remuxTsFileToFragmentedMp4(
                sourceTs: source,
                outputMp4: output,
                isCancelled: cancel,
              ),
              throwsA(isA<TsRemuxCancelled>()),
            );
            expect(reached, isTrue);
            expect(await output.readAsString(), 'KEEP');
            expect(
              await directory
                  .list()
                  .where((entry) => entry is Directory)
                  .isEmpty,
              isTrue,
            );
          },
          timeout: const Timeout(Duration(minutes: 2)),
        );
      }
    },
    skip: mediaToolsAvailable ? false : '需要本机 ffmpeg 和 ffprobe，不能以跳过作为媒体验证通过',
  );
}
