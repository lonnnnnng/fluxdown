import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/queue_order.dart';

void main() {
  test(
    'order cache keeps latest progress and invalidates changed priority',
    () {
      final now = DateTime.utc(2026, 12, 1);
      final first = DownloadTask.create(
        source: 'https://example.test/a',
        outputFolder: '/tmp',
      ).copyWith(createdAt: now);
      final second = DownloadTask.create(
        source: 'https://example.test/b',
        outputFolder: '/tmp',
      ).copyWith(createdAt: now.add(const Duration(seconds: 1)));
      final cache = QueueOrderCache();
      expect(cache.order([first, second], now: now).map((t) => t.id), [
        first.id,
        second.id,
      ]);
      final progress = first.copyWith(downloadedBytes: 123);
      expect(
        cache.order([progress, second], now: now).first.downloadedBytes,
        123,
      );
      expect(
        cache
            .order([progress, second.copyWith(queuePriority: 1)], now: now)
            .first
            .id,
        second.id,
      );
    },
  );
  test('paused time never ages a resumed low priority task', () {
    final now = DateTime.utc(2026, 12, 1, 12);
    final old =
        DownloadTask.create(
          source: 'https://example.test/a',
          outputFolder: '/tmp',
        ).copyWith(
          createdAt: now.subtract(const Duration(days: 2)),
          state: DownloadState.paused,
          queuePriority: -1,
        );
    final resumed = old.copyWith(state: DownloadState.queued, updatedAt: now);
    final high = DownloadTask.create(
      source: 'https://example.test/b',
      outputFolder: '/tmp',
    ).copyWith(queuePriority: 1, queuedAt: now);
    expect(resumed.queuedAt, now);
    expect(compareQueueOrder(high, resumed, now: now), lessThan(0));
    expect(
      compareQueueOrder(high, old, now: now.add(const Duration(days: 10))),
      lessThan(0),
    );
    final roundTrip = DownloadTask.fromJson(resumed.toJson());
    expect(roundTrip.queuedAt, now);
  });
}
