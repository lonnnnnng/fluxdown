import 'core_bridge.dart';
import 'download_task.dart';

typedef TorrentFileProgressLoader =
    Future<List<int?>> Function(
      DownloadTask task,
      List<TorrentFileEntry> files,
    );

Future<List<int?>> loadTorrentFileProgress(
  DownloadTask task,
  List<TorrentFileEntry> files,
) async {
  if (task.state == DownloadState.finished) {
    return files.map<int?>((file) => file.size).toList(growable: false);
  }
  try {
    return torrentRuntimeFileBytes(
      files,
      FluxDownCoreBridge.torrentRuntimeDetails(task.id),
    );
  } on Object {
    return List<int?>.filled(files.length, null, growable: false);
  }
}

List<int?> torrentRuntimeFileBytes(
  List<TorrentFileEntry> files,
  Map<String, Object?>? details,
) {
  // 作者: long。任务暂停/旧库/原生回退无 Rust 句柄时只显示未知，不重新拉取 metadata 或读取预分配磁盘块。
  if (details?['runtime'] != true || details?['files'] is! List) {
    return List<int?>.filled(files.length, null, growable: false);
  }
  final byIndex = <int, num?>{};
  for (final value in details!['files'] as List) {
    if (value is Map && value['index'] is int) {
      byIndex[value['index'] as int] = value['progress_bytes'] is num
          ? value['progress_bytes'] as num
          : null;
    }
  }
  return files
      .map<int?>((file) {
        final bytes = byIndex[file.index];
        return bytes == null || bytes < 0
            ? null
            : bytes.toInt().clamp(0, file.size).toInt();
      })
      .toList(growable: false);
}
