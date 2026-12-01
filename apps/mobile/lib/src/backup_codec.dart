import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'backup_settings.dart';

const maxBackupBytes = 32 * 1024 * 1024;
const maxBackupTasks = 10000;

List<int> encodeBackup(Map<String, Object?> backup) {
  _validateShape(backup);
  final bytes = utf8.encode(jsonEncode(backup));
  if (bytes.length > maxBackupBytes) throw const FormatException('备份超过 32 MiB');
  return bytes;
}

void validateBackupEnvelope(Map<String, Object?> backup) {
  encodeBackup(backup);
}

void _validateShape(Map<String, Object?> backup) {
  final format = backup['format'];
  if (![
        'fluxdown-mobile',
        'fluxdown-desktop',
        'fluxdown-queue',
      ].contains(format) ||
      backup['version'] != 1) {
    throw const FormatException('备份格式或版本不支持');
  }
  final queue = format == 'fluxdown-queue' ? backup : backup['queue'];
  final native = queue is Map ? queue['tasks'] : null;
  final mobile = backup['mobileTasks'] ?? const [];
  if ((queue != null && (queue is! Map || native is! List)) ||
      mobile is! List) {
    throw const FormatException('备份任务列表无效');
  }
  final count = (native is List ? native.length : 0) + mobile.length;
  // 作者: long。混合队列必须按两部分合计限制，不能分别允许各一万条导致导出后无法恢复。
  if (count > maxBackupTasks) throw const FormatException('备份任务数量超过 10000');
}

/// 作者: long。一次验证后的不可变快照供预览及确认复用，避免同一文件反复做整份 JSON 编码。
class PreparedBackup {
  PreparedBackup._(this.data);
  final Map<String, Object?> data;

  static Object? _freeze(Object? value) {
    if (value is Map) {
      return Map<String, Object?>.unmodifiable(
        value.map((key, item) => MapEntry(key as String, _freeze(item))),
      );
    }
    if (value is List) return List<Object?>.unmodifiable(value.map(_freeze));
    return value;
  }

  static Future<PreparedBackup> fromValue(Map<String, Object?> data) =>
      Isolate.run(() {
        validateBackupEnvelope(data);
        return PreparedBackup._(_freeze(data) as Map<String, Object?>);
      });

  static Future<PreparedBackup> read({String? path, Uint8List? bytes}) =>
      Isolate.run(() async {
        if (bytes == null) {
          if (path == null) throw const FormatException('无法读取备份文件');
          final file = await File(path).open();
          try {
            if (await file.length() > maxBackupBytes) {
              throw const FormatException('备份超过 32 MiB');
            }
            bytes = await file.read(maxBackupBytes + 1);
          } finally {
            await file.close();
          }
        }
        if (bytes!.length > maxBackupBytes) {
          throw const FormatException('备份超过 32 MiB');
        }
        final decoded = jsonDecode(utf8.decode(bytes!));
        if (decoded is! Map) throw const FormatException('备份格式不支持');
        final data = decoded.cast<String, Object?>();
        // 作者: long。原始文件大小已验证，不能为检查大小再次创建 JSON 字符串和 UTF-8 副本。
        _validateShape(data);
        if (data['settings'] is Map) {
          data['settings'] = mobileBackupSettings(
            (data['settings'] as Map).cast<String, Object?>(),
          );
        }
        return PreparedBackup._(_freeze(data) as Map<String, Object?>);
      });
}

Future<Uint8List> encodeBackupInBackground(
  Map<String, Object?> data, {
  bool diagnostics = false,
}) => Isolate.run(() {
  final bytes = diagnostics
      ? utf8.encode(jsonEncode(data))
      : encodeBackup(data);
  if (bytes.length > maxBackupBytes) throw const FormatException('导出超过 32 MiB');
  return bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
});
