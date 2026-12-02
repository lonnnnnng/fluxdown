import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/scheduled_wakeup.dart';

void main() {
  testWidgets(
    'scheduled wakeup fires once, pauses when full, and ignores manual pauses',
    (tester) async {
      var calls = 0;
      final wakeup = ScheduledWakeup(() => calls++);
      addTearDown(wakeup.dispose);
      final scheduled = DownloadTask.create(
        source: 'https://example.test/a',
        outputFolder: '/tmp',
      ).copyWith(scheduledAt: DateTime.now().add(const Duration(seconds: 5)));
      wakeup.update([scheduled], 1, {});
      await tester.pump(const Duration(seconds: 6));
      expect(calls, 1);
      await tester.pump(const Duration(seconds: 30));
      expect(calls, 1);
      wakeup.update([scheduled], 1, {'active'});
      await tester.pump(const Duration(seconds: 10));
      expect(calls, 1);
      wakeup.update([scheduled.copyWith(state: DownloadState.paused)], 1, {});
      await tester.pump(const Duration(seconds: 10));
      expect(calls, 1);
      wakeup.update([scheduled.copyWith(scheduledAt: DateTime(2000))], 1, {});
      await tester.pump(const Duration(seconds: 2));
      expect(calls, 2);
      wakeup.update([], 1, {});
      await tester.pump(const Duration(seconds: 30));
      expect(calls, 2);
    },
  );
}
