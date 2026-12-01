Map<String, Object?> exportBackupSettings(Map<String, Object?> value) => {
  'format': 'fluxdown-settings',
  'version': 1,
  'concurrency': value['concurrency'],
  'threads': value['threads'],
  'retries': value['retries'],
  'speedLimitBytesPerSecond': ((value['speedLimitKbps'] as num?) ?? 0) * 1024,
  'mobile': value,
};

Map<String, Object?> mobileBackupSettings(Map<String, Object?> value) {
  final shared = value['format'] == 'fluxdown-settings';
  if (shared && value['version'] != 1) throw const FormatException('设置备份版本不支持');
  final result = <String, Object?>{
    if (shared && value['mobile'] is Map)
      ...(value['mobile'] as Map).cast<String, Object?>(),
    if (!shared) ...value,
  };
  final numbers = [
    ('concurrency', value['concurrency'], 1, 30),
    ('threads', value['threads'] ?? value['threadCount'], 1, 32),
    ('retries', value['retries'] ?? value['retryAttempts'], 0, 10),
  ];
  for (final (key, raw, min, max) in numbers) {
    if (raw is num && raw.isFinite) result[key] = raw.round().clamp(min, max);
  }
  final bytes = shared
      ? value['speedLimitBytesPerSecond']
      : value['speedLimitMbps'] is num
      ? (value['speedLimitMbps'] as num) * 1048576
      : null;
  // 作者: long。备份统一字节/秒，旧桌面 MiB/s 与移动 KiB/s 显式换算，不把同义字段静默忽略。
  if (bytes is num && bytes.isFinite && bytes >= 0) {
    // 作者: long。移动端最小单位为1KiB/s，不能把正限速四舍五入成表示不限速的0。
    result['speedLimitKbps'] = bytes == 0
        ? 0
        : (bytes / 1024).round().clamp(1, 1 << 53);
  }
  return result;
}
