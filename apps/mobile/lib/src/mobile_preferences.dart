import 'dart:async';
import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

class MobilePreferences {
  static const snapshotKey = 'fluxdown.settingsSnapshot';
  static const managedKeys = {
    'fluxdown.outputFolder',
    'fluxdown.queueConcurrency',
    'fluxdown.downloadThreadCount',
    'fluxdown.retryAttempts',
    'fluxdown.speedLimitKbps',
    'fluxdown.themeMode',
    'fluxdown.language',
  };
  static Future<void> _tail = Future.value();

  static Future<Map<String, Object?>> load() async {
    final preferences = await SharedPreferences.getInstance();
    final values = <String, Object?>{
      for (final key in preferences.getKeys())
        if (managedKeys.contains(key)) key: preferences.get(key),
    };
    final raw = preferences.getString(snapshotKey);
    if (raw != null) {
      final stored = jsonDecode(raw) as Map;
      if (stored['version'] != 1 || stored['values'] is! Map) {
        throw const FormatException('设置格式不支持');
      }
      values.addAll((stored['values'] as Map).cast<String, Object?>());
    }
    return values;
  }

  static Future<void> update(Map<String, Object?> changes) {
    if (changes.keys.any((key) => !managedKeys.contains(key))) {
      throw ArgumentError('不支持的设置项');
    }
    final operation = _tail.then((_) async {
      final preferences = await SharedPreferences.getInstance();
      final previous = await load();
      if (changes.entries.every(
        (entry) => previous[entry.key] == entry.value,
      )) {
        return;
      }
      final next = {...previous, ...changes};
      // 作者: long。整组设置写入一个快照后才生效，避免恢复中途使用新并发配旧限速启动队列。
      try {
        if (!await preferences.setString(
          snapshotKey,
          jsonEncode({'version': 1, 'values': next}),
        )) {
          throw StateError('设置保存失败，请重试');
        }
      } catch (_) {
        // 作者: long。SharedPreferences 先改内存缓存，写失败后必须从持久层重载，不能把未保存值当成已提交。
        await preferences.reload();
        rethrow;
      }
    });
    _tail = operation.catchError((Object _) {});
    return operation;
  }
}
