import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/mobile_torrent.dart';

void main() {
  test(
    'torrent update serializer preserves order after a failed update',
    () async {
      final errors = <Object>[];
      final serializer = TorrentUpdateSerializer(
        onError: (error, _) => errors.add(error),
      );
      final events = <String>[];
      final firstStarted = Completer<void>();
      final releaseFirst = Completer<void>();

      serializer.enqueue(() async {
        events.add('first-start');
        firstStarted.complete();
        await releaseFirst.future;
        events.add('first-fail');
        throw StateError('synthetic update failure');
      });
      await firstStarted.future;

      serializer.enqueue(() async {
        events.add('second');
      });
      expect(events, ['first-start']);

      releaseFirst.complete();
      await serializer.idle;
      expect(errors.single, isA<StateError>());
      expect(events, ['first-start', 'first-fail', 'second']);

      serializer.enqueue(() async {
        events.add('third');
      });
      await serializer.idle;
      expect(events, ['first-start', 'first-fail', 'second', 'third']);
    },
  );

  test(
    'slow progress coalesces a burst and keeps the latest snapshot',
    () async {
      final serializer = TorrentUpdateSerializer(
        onError: (error, _) => fail('$error'),
      );
      final release = Completer<void>();
      final events = <int>[];
      serializer.enqueue(() async {
        events.add(0);
        await release.future;
      });
      for (var i = 1; i <= 10000; i++) {
        final value = i;
        serializer.enqueue(() async {
          events.add(value);
        });
      }
      release.complete();
      await serializer.idle;
      expect(events, [0, 10000]);
    },
  );

  test(
    'terminal state survives late progress and close drops pending work',
    () async {
      final serializer = TorrentUpdateSerializer(
        onError: (error, _) => fail('$error'),
      );
      final release = Completer<void>();
      final events = <String>[];
      serializer.enqueue(() async {
        await release.future;
      });
      serializer.enqueue(() async {
        events.add('finished');
      }, terminal: true);
      for (var i = 0; i < 1000; i++) {
        serializer.enqueue(() async {
          events.add('stale-progress');
        });
      }
      release.complete();
      await serializer.idle;
      expect(events, ['finished']);

      final blocked = Completer<void>();
      serializer.enqueue(() async {
        await blocked.future;
      });
      serializer.enqueue(() async {
        events.add('cancelled-pending');
      });
      serializer.close();
      serializer.enqueue(() async {
        events.add('after-close');
      });
      blocked.complete();
      await serializer.idle;
      expect(events, ['finished']);
    },
  );
}
