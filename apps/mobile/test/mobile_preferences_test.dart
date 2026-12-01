import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:fluxdown_mobile/src/mobile_preferences.dart';

class FailingPreferences extends InMemorySharedPreferencesStore {
  FailingPreferences() : super.empty();
  bool fail = false;
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (fail) return false;
    return super.setValue(type, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'failed atomic settings write restores cache and later writes do not persist failed values',
    () async {
      SharedPreferences.setMockInitialValues({});
      final store = FailingPreferences();
      SharedPreferencesStorePlatform.instance = store;
      await MobilePreferences.update({
        'fluxdown.queueConcurrency': 5,
        'fluxdown.speedLimitKbps': 100,
      });
      store.fail = true;
      await expectLater(
        MobilePreferences.update({
          'fluxdown.queueConcurrency': 9,
          'fluxdown.speedLimitKbps': 900,
        }),
        throwsStateError,
      );
      expect((await MobilePreferences.load())['fluxdown.queueConcurrency'], 5);
      expect((await MobilePreferences.load())['fluxdown.speedLimitKbps'], 100);
      store.fail = false;
      await MobilePreferences.update({'fluxdown.retryAttempts': 4});
      expect((await MobilePreferences.load())['fluxdown.queueConcurrency'], 5);
    },
  );
  test(
    'concurrent edits serialize without losing other settings and legacy keys migrate',
    () async {
      SharedPreferences.setMockInitialValues({'fluxdown.queueConcurrency': 3});
      await Future.wait([
        MobilePreferences.update({'fluxdown.downloadThreadCount': 12}),
        MobilePreferences.update({'fluxdown.retryAttempts': 7}),
      ]);
      final loaded = await MobilePreferences.load();
      expect(loaded['fluxdown.queueConcurrency'], 3);
      expect(loaded['fluxdown.downloadThreadCount'], 12);
      expect(loaded['fluxdown.retryAttempts'], 7);
    },
  );
}
