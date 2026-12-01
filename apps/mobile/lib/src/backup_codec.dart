import 'dart:convert';

const maxBackupBytes = 32 * 1024 * 1024;
const maxBackupTasks = 10000;

List<int> encodeBackup(Map<String, Object?> backup) {
  validateBackupEnvelope(backup);
  return utf8.encode(jsonEncode(backup));
}

void validateBackupEnvelope(Map<String, Object?> backup) {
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
  if (utf8.encode(jsonEncode(backup)).length > maxBackupBytes) {
    throw const FormatException('备份超过 32 MiB');
  }
}
