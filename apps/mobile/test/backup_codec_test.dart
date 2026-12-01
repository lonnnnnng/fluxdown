import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/backup_codec.dart';
import 'package:fluxdown_mobile/src/backup_settings.dart';

void main() {
  test('background codec returns immutable validated snapshot', () async {
    final source = <String, Object?>{
      'format': 'fluxdown-mobile',
      'version': 1,
      'mobileTasks': [],
      'settings': {'threadCount': 16, 'speedLimitMbps': 1.5},
    };
    final bytes = await encodeBackupInBackground(source);
    final prepared = await PreparedBackup.read(bytes: bytes);
    expect((prepared.data['settings'] as Map)['speedLimitKbps'], 1536);
    expect(
      () => (prepared.data['mobileTasks'] as List).add({}),
      throwsUnsupportedError,
    );
    expect(() => prepared.data['version'] = 99, throwsUnsupportedError);
    source['version'] = 2;
    expect(prepared.data['version'], 1);
    await expectLater(PreparedBackup.fromValue(source), throwsFormatException);
  });
  test(
    'desktop legacy and shared settings convert byte units and preserve native preferences',
    () {
      final desktop = {
        'concurrency': 5,
        'threadCount': 16,
        'retryAttempts': 3,
        'speedLimitMbps': 1.5,
        'outputDir': '/desktop',
      };
      final restored = mobileBackupSettings(desktop);
      expect(restored['threads'], 16);
      expect(restored['retries'], 3);
      expect(restored['speedLimitKbps'], 1536);
      expect(restored['outputFolder'], isNull);
      expect(
        mobileBackupSettings({'speedLimitMbps': 0.0001})['speedLimitKbps'],
        1,
      );
      final mobile = {
        'concurrency': 3,
        'threads': 8,
        'retries': 2,
        'speedLimitKbps': 2048,
        'theme': 'dark',
        'outputFolder': '/phone',
      };
      final roundTrip = mobileBackupSettings(exportBackupSettings(mobile));
      for (final key in mobile.keys) {
        expect(roundTrip[key], mobile[key]);
      }
    },
  );
  test('mixed tasks share one export and import count budget', () {
    final backup = <String, Object?>{
      'format': 'fluxdown-mobile',
      'version': 1,
      'queue': {'tasks': List.filled(9999, {})},
      'mobileTasks': [{}],
    };
    expect(encodeBackup(backup), isNotEmpty);
    backup['mobileTasks'] = [{}, {}];
    expect(() => encodeBackup(backup), throwsFormatException);
    expect(() => validateBackupEnvelope(backup), throwsFormatException);
  });
  test('wrapped version and UTF8 bytes are bounded before save', () {
    final backup = <String, Object?>{
      'format': 'fluxdown-mobile',
      'version': 1,
      'mobileTasks': [],
      'note': '中' * (maxBackupBytes ~/ 3 + 1),
    };
    expect(() => encodeBackup(backup), throwsFormatException);
    expect(
      () => validateBackupEnvelope({
        'format': 'future',
        'version': 1,
        'queue': {'tasks': []},
      }),
      throwsFormatException,
    );
  });
}
