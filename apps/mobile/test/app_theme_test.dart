import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('new installs and unknown saved themes follow the system', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await loadMobileThemeMode(), ThemeMode.system);
    SharedPreferences.setMockInitialValues({'fluxdown.themeMode': 'obsolete'});
    expect(await loadMobileThemeMode(), ThemeMode.system);
  });

  test('all theme choices survive reloading preferences', () async {
    SharedPreferences.setMockInitialValues({});
    for (final mode in [ThemeMode.dark, ThemeMode.light, ThemeMode.system]) {
      await saveMobileThemeMode(mode);
      await (await SharedPreferences.getInstance()).reload();
      expect(await loadMobileThemeMode(), mode);
    }
  });
}
