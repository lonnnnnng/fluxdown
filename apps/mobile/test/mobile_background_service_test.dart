import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/mobile_background_service.dart';
import 'package:fluxdown_mobile/src/download_run_tracker.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('dev.fluxdown.mobile/background');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test(
    'overlapping manual and queued downloads retain foreground service',
    () async {
      final tracker = DownloadRunTracker(MobileBackgroundService());
      final first = Completer<void>();
      final second = Completer<void>();
      final entered = Completer<void>();
      final a = tracker.run(() async {
        expect(calls.last.method, 'startForegroundDownload');
        entered.complete();
        await first.future;
      });
      await entered.future;
      final b = tracker.run(() => second.future);
      first.complete();
      await a;
      expect(tracker.isActive, isTrue);
      expect(
        calls.where((call) => call.method == 'stopForegroundDownload'),
        isEmpty,
      );
      second.complete();
      await b;
      expect(tracker.isActive, isFalse);
      expect(calls.map((call) => call.method), [
        'startForegroundDownload',
        'stopForegroundDownload',
      ]);
    },
  );

  test(
    'expired foreground start never runs transfer and next foreground attempt recovers',
    () async {
      var denied = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'startForegroundDownload' && denied) {
              throw PlatformException(code: 'background_expired');
            }
            return null;
          });
      final tracker = DownloadRunTracker(MobileBackgroundService());
      var started = false;
      await expectLater(
        tracker.run(() async {
          started = true;
        }),
        throwsA(isA<PlatformException>()),
      );
      expect(started, isFalse);
      expect(tracker.isActive, isFalse);
      denied = false;
      await tracker.run(() async {
        started = true;
      });
      expect(started, isTrue);
    },
  );

  test(
    'bridges queue lifecycle and progress without leaking secrets',
    () async {
      final service = MobileBackgroundService();
      await service.start(runningTasks: 2);
      await service.update(
        runningTasks: 1,
        finishedTasks: 3,
        totalTasks: 4,
        progressPercent: 127,
      );
      await service.stop();

      expect(calls.map((call) => call.method), [
        'startForegroundDownload',
        'updateForegroundDownload',
        'stopForegroundDownload',
      ]);
      expect(calls[0].arguments, {'runningTasks': 2});
      expect(calls[1].arguments, {
        'runningTasks': 1,
        'finishedTasks': 3,
        'totalTasks': 4,
        'progressPercent': 100,
      });
    },
  );

  test('bridges iOS short background window separately', () async {
    final service = MobileBackgroundService();
    await service.beginIosBackgroundWindow();
    await service.endIosBackgroundWindow();

    expect(calls.map((call) => call.method), [
      'beginBackgroundWindow',
      'endBackgroundWindow',
    ]);
  });

  test('iOS expiration notifies the queue owner', () async {
    final service = MobileBackgroundService();
    var expired = false;
    service.setExpirationHandler(() async {
      expired = true;
    });
    final reply = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          'dev.fluxdown.mobile/background',
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('backgroundExpired'),
          ),
          (_) => reply.complete(),
        );
    await reply.future;
    expect(expired, isTrue);
    service.setExpirationHandler(null);
  });
}
