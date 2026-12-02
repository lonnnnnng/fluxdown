import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/incoming_downloads.dart';

void main() {
  testWidgets('repeated delivery never duplicates active or queued imports', (
    tester,
  ) async {
    final inbox = IncomingDownloads();
    final first = Completer<void>();
    final deliveries = <Map<String, String>>[
      {'id': 'first', 'source': 'first.torrent'},
    ];
    final received = <String>[];
    final acknowledged = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      IncomingDownloads.channel,
      (call) async {
        if (call.method == 'take') {
          final result = List.of(deliveries);
          deliveries.clear();
          return result;
        }
        if (call.method == 'acknowledge') {
          acknowledged.addAll(
            ((call.arguments as Map)['ids'] as List).cast<String>(),
          );
        }
        return null;
      },
    );
    inbox.start((item) async {
      received.add(item['id']!);
      if (item['id'] == 'first') await first.future;
    });
    await tester.pump(const Duration(seconds: 1));
    deliveries.addAll([
      {'id': 'first', 'source': 'first.torrent'},
      {'id': 'next', 'source': 'next.torrent'},
      {'id': 'next', 'source': 'next.torrent'},
    ]);
    await tester.pump(const Duration(seconds: 1));
    expect(inbox.deferred, isEmpty);
    first.complete();
    await tester.pump();
    expect(received, ['first', 'next']);
    expect(acknowledged, ['first', 'next']);
    inbox.stop();
    await tester.pump();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      IncomingDownloads.channel,
      null,
    );
  });

  testWidgets('full consumer preserves overflow until explicit discard', (
    tester,
  ) async {
    final inbox = IncomingDownloads();
    final first = Completer<void>();
    final deliveries = List.generate(
      201,
      (index) => {'id': '$index', 'source': '$index.torrent'},
    );
    final acknowledged = <String>[];
    var received = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      IncomingDownloads.channel,
      (call) async {
        if (call.method == 'take') {
          final result = List.of(deliveries);
          deliveries.clear();
          return result;
        }
        if (call.method == 'acknowledge') {
          acknowledged.addAll(
            ((call.arguments as Map)['ids'] as List).cast<String>(),
          );
        }
        return null;
      },
    );
    inbox.start((item) async {
      received++;
      if (item['id'] == '0') await first.future;
    });
    await tester.pump(const Duration(seconds: 1));
    expect(inbox.deferred.single['id'], '200');
    expect(acknowledged, isEmpty);
    first.complete();
    await tester.pump();
    expect(received, 200);
    expect(acknowledged.length, 200);
    expect(acknowledged, isNot(contains('200')));
    await inbox.discardDeferred(inbox.deferred.single);
    expect(acknowledged.last, '200');
    expect(inbox.deferred, isEmpty);
    inbox.stop();
    await tester.pump();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      IncomingDownloads.channel,
      null,
    );
  });

  testWidgets('failed acknowledgement retries without reopening the import', (
    tester,
  ) async {
    final inbox = IncomingDownloads();
    var received = 0;
    var attempts = 0;
    var acknowledged = false;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      IncomingDownloads.channel,
      (call) async {
        if (call.method == 'take') {
          return acknowledged
              ? []
              : [
                  {'id': 'confirmed', 'source': 'confirmed.torrent'},
                ];
        }
        if (call.method == 'acknowledge') {
          attempts++;
          if (attempts == 1) throw PlatformException(code: 'write_failed');
          acknowledged = true;
        }
        return null;
      },
    );
    inbox.start((_) async => received++);
    await tester.pump(const Duration(seconds: 1));
    await inbox.cleanup();
    expect(received, 1);
    expect(acknowledged, isFalse);
    expect(attempts, 1);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(acknowledged, isTrue);
    expect(received, 1);
    expect(inbox.deferred, isEmpty);
    inbox.stop();
    await tester.pump();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      IncomingDownloads.channel,
      null,
    );
  });
}
