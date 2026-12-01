import 'package:uuid/uuid.dart';
import 'package:path/path.dart' as p;

import 'protocol.dart';

enum DownloadState { queued, running, paused, handedOff, finished, failed }

class TorrentFileEntry {
  const TorrentFileEntry({
    required this.index,
    required this.path,
    required this.name,
    required this.size,
    this.isStreamable = false,
  });

  factory TorrentFileEntry.fromJson(Map<String, Object?> json) {
    return TorrentFileEntry(
      index: json['index'] as int? ?? 0,
      path: json['path'] as String? ?? '',
      name: json['name'] as String? ?? '',
      size: json['size'] as int? ?? 0,
      isStreamable: json['isStreamable'] as bool? ?? false,
    );
  }

  final int index;
  final String path;
  final String name;
  final int size;
  final bool isStreamable;

  Map<String, Object?> toJson() {
    return {
      'index': index,
      'path': path,
      'name': name,
      'size': size,
      'isStreamable': isStreamable,
    };
  }
}

class DownloadTask {
  DownloadTask({
    required this.id,
    required this.source,
    required this.outputFolder,
    required this.fileName,
    required this.protocol,
    required this.state,
    required this.createdAt,
    required this.updatedAt,
    this.revision = 0,
    this.queuePriority = 0,
    this.queueOrder = 0,
    this.queuedAt,
    this.completedOutputPath,
    this.downloadedBytes = 0,
    this.totalBytes,
    this.error,
    this.startedAt,
    this.pausedAt,
    this.finishedAt,
    this.handoffBackend,
    this.handedOffAt,
    this.currentSpeedBytesPerSecond = 0,
    this.torrentName,
    this.torrentFiles = const [],
    this.selectedTorrentFileIndexes,
    this.expectedSha256,
    this.credentialRef,
    this.speedLimitMbps,
    this.hlsVariantIndex,
    this.hlsAudioLanguage,
    this.hlsKeepTransportStream = false,
    this.hlsPendingFinalize = false,
    this.restartPending = false,
    this.outputIdentitySource,
    this.outputOwner,
    this.scheduledAt,
  });

  factory DownloadTask.create({
    required String source,
    required String outputFolder,
    String? fileName,
    String? torrentName,
    List<TorrentFileEntry> torrentFiles = const [],
    List<int>? selectedTorrentFileIndexes,
    String? expectedSha256,
    String? credentialRef,
    double? speedLimitMbps,
    int? hlsVariantIndex,
    String? hlsAudioLanguage,
    bool hlsKeepTransportStream = false,
    DateTime? scheduledAt,
  }) {
    final now = DateTime.now().toUtc();
    final protocol = detectProtocol(source);
    return DownloadTask(
      id: const Uuid().v4(),
      source: source.trim(),
      outputFolder: outputFolder.trim(),
      fileName: normalizeFileName(
        fileName?.trim().isNotEmpty == true
            ? fileName!.trim()
            : suggestedFileName(source),
      ),
      protocol: protocol,
      state: DownloadState.queued,
      createdAt: now,
      updatedAt: now,
      queuedAt: now,
      scheduledAt: scheduledAt?.toUtc(),
      torrentName: torrentName,
      torrentFiles: List.unmodifiable(torrentFiles),
      selectedTorrentFileIndexes: selectedTorrentFileIndexes == null
          ? null
          : List.unmodifiable(selectedTorrentFileIndexes),
      expectedSha256: expectedSha256,
      credentialRef: credentialRef?.trim().isEmpty == true
          ? null
          : credentialRef?.trim(),
      speedLimitMbps: speedLimitMbps,
      hlsVariantIndex: hlsVariantIndex,
      hlsAudioLanguage: hlsAudioLanguage,
      hlsKeepTransportStream: hlsKeepTransportStream,
    );
  }

  factory DownloadTask.fromJson(Map<String, Object?> json) {
    final state = DownloadState.values.byName(json['state'] as String);
    final protocol = _knownProtocol(json['protocol'] as String?);
    final updatedAt = DateTime.parse(json['updatedAt'] as String);
    final pausedAt =
        _dateTimeFromJson(json['pausedAt']) ??
        (state == DownloadState.paused ? updatedAt : null);
    return DownloadTask(
      id: json['id'] as String,
      source: json['source'] as String,
      outputOwner: json['outputOwner'] as String?,
      scheduledAt: _dateTimeFromJson(json['scheduledAt']),
      outputFolder: json['outputFolder'] as String,
      fileName: json['fileName'] as String,
      protocol: protocol,
      state: state,
      createdAt: DateTime.parse(json['createdAt'] as String),
      updatedAt: updatedAt,
      revision: json['revision'] as int? ?? 0,
      queuePriority: json['queuePriority'] as int? ?? 0,
      queueOrder: json['queueOrder'] as int? ?? 0,
      queuedAt: _dateTimeFromJson(json['queuedAt']),
      completedOutputPath: json['completedOutputPath'] as String?,
      downloadedBytes: json['downloadedBytes'] as int? ?? 0,
      totalBytes: json['totalBytes'] as int?,
      error: json['error'] as String?,
      startedAt: _dateTimeFromJson(json['startedAt']),
      pausedAt: pausedAt,
      finishedAt: _dateTimeFromJson(json['finishedAt']),
      handoffBackend: json['handoffBackend'] as String?,
      handedOffAt: _dateTimeFromJson(json['handedOffAt']),
      currentSpeedBytesPerSecond:
          json['currentSpeedBytesPerSecond'] as int? ?? 0,
      torrentName: json['torrentName'] as String?,
      torrentFiles:
          (json['torrentFiles'] as List<Object?>?)
              ?.whereType<Map>()
              .map(
                (item) =>
                    TorrentFileEntry.fromJson(Map<String, Object?>.from(item)),
              )
              .toList(growable: false) ??
          const [],
      selectedTorrentFileIndexes:
          (json['selectedTorrentFileIndexes'] as List<Object?>?)
              ?.map(_intFromJson)
              .whereType<int>()
              .toList(growable: false),
      expectedSha256: json['expectedSha256'] as String?,
      credentialRef: json['credentialRef'] as String?,
      speedLimitMbps: _doubleFromJson(json['speedLimitMbps']),
      hlsVariantIndex: _intFromJson(json['hlsVariantIndex']),
      hlsAudioLanguage: json['hlsAudioLanguage'] as String?,
      hlsKeepTransportStream: json['hlsKeepTransportStream'] as bool? ?? false,
      hlsPendingFinalize: json['hlsPendingFinalize'] as bool? ?? false,
      restartPending: json['restartPending'] as bool? ?? false,
    );
  }

  final String id;
  final String source;
  final String? outputOwner;
  final DateTime? scheduledAt;
  bool get readyToStart =>
      scheduledAt == null || !scheduledAt!.isAfter(DateTime.now());
  final String outputFolder;
  final String fileName;
  final String protocol;
  final DownloadState state;
  final int downloadedBytes;
  final int? totalBytes;
  final String? error;
  final DateTime createdAt;
  final DateTime updatedAt;
  final int revision;
  final int queuePriority;
  final int queueOrder;
  final DateTime? queuedAt;
  final String? completedOutputPath;
  final DateTime? startedAt;
  final DateTime? pausedAt;
  final DateTime? finishedAt;

  /// 外部客户端接收链接的方式；存在时只表示移交成功，不表示外部文件已完成。
  final String? handoffBackend;
  final DateTime? handedOffAt;
  final int currentSpeedBytesPerSecond;
  final String? torrentName;
  final List<TorrentFileEntry> torrentFiles;
  final List<int>? selectedTorrentFileIndexes;
  final String? expectedSha256;

  /// 系统凭据库引用名；移动端只做 schema 透传，不在普通队列中保存密码。
  final String? credentialRef;
  final double? speedLimitMbps;
  final int? hlsVariantIndex;
  final String? hlsAudioLanguage;
  final bool hlsKeepTransportStream;
  final bool hlsPendingFinalize;
  final bool restartPending;
  // 作者: long。仅运行期保留凭据注入前的原始来源，跨引擎文件归属一致且不写入持久化 JSON。
  final String? outputIdentitySource;

  double? get progress {
    final total = totalBytes;
    if (total == null || total <= 0) return null;
    return (downloadedBytes / total).clamp(0, 1).toDouble();
  }

  bool get canRun =>
      state == DownloadState.queued ||
      state == DownloadState.paused ||
      state == DownloadState.failed;
  bool get canPause => state == DownloadState.running;
  Duration? get elapsed {
    final start = startedAt;
    if (start == null) return null;
    final end =
        finishedAt ??
        (state == DownloadState.paused ? pausedAt : null) ??
        (state == DownloadState.handedOff ? handedOffAt ?? updatedAt : null) ??
        DateTime.now().toUtc();
    if (end.isBefore(start)) return Duration.zero;
    return end.difference(start);
  }

  int get averageSpeedBytesPerSecond {
    final elapsedTime = elapsed;
    if (elapsedTime == null ||
        elapsedTime.inMilliseconds <= 0 ||
        downloadedBytes <= 0) {
      return 0;
    }
    return (downloadedBytes * 1000 / elapsedTime.inMilliseconds).round();
  }

  bool get isTorrentLike => protocol == 'torrent' || protocol == 'magnet';
  bool get hasTorrentFolder => isTorrentLike && torrentFiles.isNotEmpty;

  List<int> get effectiveSelectedTorrentFileIndexes {
    final selected = selectedTorrentFileIndexes;
    if (selected != null && selected.isNotEmpty) {
      return List.unmodifiable(selected);
    }
    return List.unmodifiable(torrentFiles.map((file) => file.index));
  }

  List<TorrentFileEntry> get selectedTorrentFiles {
    if (torrentFiles.isEmpty) return const [];
    final selected = effectiveSelectedTorrentFileIndexes.toSet();
    return torrentFiles
        .where((file) => selected.contains(file.index))
        .toList(growable: false);
  }

  int? get selectedTorrentTotalBytes {
    final files = selectedTorrentFiles;
    if (files.isEmpty) return null;
    return files.fold<int>(0, (total, file) => total + file.size);
  }

  String get torrentFolderName {
    if (!isTorrentLike) return fileName;
    final metadataName = torrentName?.trim();
    if (metadataName != null && metadataName.isNotEmpty) {
      return normalizeFileName(metadataName);
    }
    final topLevelName = _commonTorrentTopLevelName(torrentFiles);
    if (topLevelName != null) {
      return normalizeFileName(topLevelName);
    }
    return fileName;
  }

  bool get isBuiltInMobile =>
      protocol == 'http' ||
      protocol == 'https' ||
      protocol == 'webdav' ||
      protocol == 'webdavs' ||
      protocol == 'ftp' ||
      protocol == 'ftps' ||
      protocol == 'sftp' ||
      protocol == 'torrent' ||
      protocol == 'magnet' ||
      protocol == 'smb' ||
      protocol == 'ed2k' ||
      protocol == 'm3u8';

  DownloadTask copyWith({
    String? source,
    String? outputIdentitySource,
    String? outputOwner,
    DateTime? scheduledAt,
    bool clearScheduledAt = false,
    String? outputFolder,
    String? fileName,
    String? protocol,
    DownloadState? state,
    int? downloadedBytes,
    int? totalBytes,
    bool clearTotalBytes = false,
    String? error,
    bool clearError = false,
    DateTime? createdAt,
    DateTime? updatedAt,
    int? revision,
    int? queuePriority,
    int? queueOrder,
    DateTime? queuedAt,
    String? completedOutputPath,
    bool clearCompletedOutputPath = false,
    DateTime? startedAt,
    bool clearStartedAt = false,
    DateTime? pausedAt,
    bool clearPausedAt = false,
    DateTime? finishedAt,
    bool clearFinishedAt = false,
    String? handoffBackend,
    bool clearHandoffBackend = false,
    DateTime? handedOffAt,
    bool clearHandedOffAt = false,
    int? currentSpeedBytesPerSecond,
    String? torrentName,
    List<TorrentFileEntry>? torrentFiles,
    List<int>? selectedTorrentFileIndexes,
    bool clearSelectedTorrentFileIndexes = false,
    bool clearTorrentMetadata = false,
    String? expectedSha256,
    String? credentialRef,
    double? speedLimitMbps,
    int? hlsVariantIndex,
    String? hlsAudioLanguage,
    bool? hlsKeepTransportStream,
    bool? hlsPendingFinalize,
    bool? restartPending,
  }) {
    final now = DateTime.now().toUtc();
    final nextUpdate =
        now.millisecondsSinceEpoch > this.updatedAt.millisecondsSinceEpoch
        ? now
        : this.updatedAt.add(const Duration(milliseconds: 1));
    return DownloadTask(
      id: id,
      source: source ?? this.source,
      outputIdentitySource: outputIdentitySource ?? this.outputIdentitySource,
      outputOwner: outputOwner ?? this.outputOwner,
      scheduledAt: clearScheduledAt ? null : scheduledAt ?? this.scheduledAt,
      outputFolder: outputFolder ?? this.outputFolder,
      fileName: fileName ?? this.fileName,
      protocol: protocol ?? this.protocol,
      state: state ?? this.state,
      downloadedBytes: downloadedBytes ?? this.downloadedBytes,
      totalBytes: clearTotalBytes ? null : totalBytes ?? this.totalBytes,
      error: clearError ? null : error ?? this.error,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? nextUpdate,
      revision: revision ?? this.revision,
      queuePriority: queuePriority ?? this.queuePriority,
      queueOrder: queueOrder ?? this.queueOrder,
      // 作者: long。恢复与重试重新开始等待，普通进度回写不能重置排队时钟。
      queuedAt:
          queuedAt ??
          (state == DownloadState.queued && this.state != DownloadState.queued
              ? updatedAt ?? nextUpdate
              : this.queuedAt),
      completedOutputPath: clearCompletedOutputPath
          ? null
          : completedOutputPath ?? this.completedOutputPath,
      startedAt: clearStartedAt ? null : startedAt ?? this.startedAt,
      pausedAt: clearPausedAt ? null : pausedAt ?? this.pausedAt,
      finishedAt: clearFinishedAt ? null : finishedAt ?? this.finishedAt,
      handoffBackend: clearHandoffBackend
          ? null
          : handoffBackend ?? this.handoffBackend,
      handedOffAt: clearHandedOffAt ? null : handedOffAt ?? this.handedOffAt,
      currentSpeedBytesPerSecond:
          currentSpeedBytesPerSecond ?? this.currentSpeedBytesPerSecond,
      torrentName: clearTorrentMetadata
          ? null
          : torrentName ?? this.torrentName,
      torrentFiles: clearTorrentMetadata
          ? const []
          : List.unmodifiable(torrentFiles ?? this.torrentFiles),
      selectedTorrentFileIndexes:
          clearTorrentMetadata || clearSelectedTorrentFileIndexes
          ? null
          : selectedTorrentFileIndexes ?? this.selectedTorrentFileIndexes,
      expectedSha256: expectedSha256 ?? this.expectedSha256,
      credentialRef: credentialRef ?? this.credentialRef,
      speedLimitMbps: speedLimitMbps ?? this.speedLimitMbps,
      hlsVariantIndex: hlsVariantIndex ?? this.hlsVariantIndex,
      hlsAudioLanguage: hlsAudioLanguage ?? this.hlsAudioLanguage,
      hlsKeepTransportStream:
          hlsKeepTransportStream ?? this.hlsKeepTransportStream,
      hlsPendingFinalize: hlsPendingFinalize ?? this.hlsPendingFinalize,
      restartPending: restartPending ?? this.restartPending,
    );
  }

  Map<String, Object?> toJson() {
    return {
      'id': id,
      'source': source,
      'outputOwner': outputOwner,
      'scheduledAt': scheduledAt?.toIso8601String(),
      'outputFolder': outputFolder,
      'fileName': fileName,
      'protocol': protocol,
      'state': state.name,
      'downloadedBytes': downloadedBytes,
      'totalBytes': totalBytes,
      'error': error,
      'createdAt': createdAt.toIso8601String(),
      'updatedAt': updatedAt.toIso8601String(),
      'revision': revision,
      'queuePriority': queuePriority,
      'queueOrder': queueOrder,
      'queuedAt': queuedAt?.toIso8601String(),
      'completedOutputPath': completedOutputPath,
      'startedAt': startedAt?.toIso8601String(),
      'pausedAt': pausedAt?.toIso8601String(),
      'finishedAt': finishedAt?.toIso8601String(),
      'handoffBackend': handoffBackend,
      'handedOffAt': handedOffAt?.toIso8601String(),
      'currentSpeedBytesPerSecond': currentSpeedBytesPerSecond,
      'torrentName': torrentName,
      'torrentFiles': torrentFiles.map((file) => file.toJson()).toList(),
      'selectedTorrentFileIndexes': selectedTorrentFileIndexes,
      'expectedSha256': expectedSha256,
      'credentialRef': credentialRef,
      'speedLimitMbps': speedLimitMbps,
      'hlsVariantIndex': hlsVariantIndex,
      'hlsAudioLanguage': hlsAudioLanguage,
      'hlsKeepTransportStream': hlsKeepTransportStream,
      'hlsPendingFinalize': hlsPendingFinalize,
      'restartPending': restartPending,
    };
  }
}

String _knownProtocol(String? value) {
  final protocol = value?.trim().toLowerCase();
  return switch (protocol) {
    'http' ||
    'https' ||
    'webdav' ||
    'webdavs' ||
    'ftp' ||
    'ftps' ||
    'sftp' ||
    'torrent' ||
    'magnet' ||
    'smb' ||
    'ed2k' ||
    'm3u8' => protocol!,
    _ => 'unknown',
  };
}

int? _intFromJson(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value?.toString() ?? '');
}

double? _doubleFromJson(Object? value) {
  if (value is num) return value.toDouble();
  return double.tryParse(value?.toString() ?? '');
}

String? _commonTorrentTopLevelName(List<TorrentFileEntry> files) {
  String? current;
  for (final file in files) {
    final normalizedPath = file.path.replaceAll('\\', '/').trim();
    final topLevel = normalizedPath
        .split('/')
        .where((part) => part.trim().isNotEmpty)
        .firstOrNull;
    if (topLevel == null) {
      return null;
    }
    current ??= topLevel;
    if (current != topLevel) {
      return null;
    }
  }
  return current;
}

DateTime? _dateTimeFromJson(Object? value) {
  if (value is! String || value.trim().isEmpty) {
    return null;
  }
  return DateTime.parse(value);
}

String suggestedFileName(String source) {
  final protocol = detectProtocol(source);
  final uri = Uri.tryParse(source.trim());
  if (protocol == 'magnet') {
    final displayName = uri?.queryParameters['dn']?.trim();
    return displayName == null || displayName.isEmpty
        ? 'magnet-download'
        : displayName;
  }
  if (protocol == 'ed2k') {
    final parts = source.trim().split('|');
    // 作者: long
    // ed2k 链接的文件名在管道分隔字段中，不能按普通 URL path 取，否则会显示成转义后的整段参数。
    if (parts.length >= 3 && parts[1].toLowerCase() == 'file') {
      final displayName = Uri.decodeComponent(parts[2]).trim();
      if (displayName.isNotEmpty) {
        return displayName;
      }
    }
  }
  final segment = uri?.pathSegments
      .where((part) => part.trim().isNotEmpty)
      .lastOrNull;
  final host = uri?.host.trim();

  if (protocol == 'm3u8') {
    final fallback = host == null || host.isEmpty ? 'playlist' : host;
    final baseName = segment == null || segment.trim().isEmpty
        ? fallback
        : p.basenameWithoutExtension(Uri.decodeComponent(segment));
    return '$baseName.mp4';
  }

  if (segment != null && segment.trim().isNotEmpty) {
    return Uri.decodeComponent(segment);
  }

  if (host != null && host.isNotEmpty) {
    return host;
  }

  return switch (protocol) {
    'm3u8' => 'playlist.mp4',
    'torrent' => 'download.torrent',
    'magnet' => 'magnet-download',
    'ed2k' => 'ed2k-download',
    _ => 'download.bin',
  };
}

String normalizeFileName(String value) {
  final normalized = value.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
  return normalized.isEmpty ? 'download.bin' : normalized;
}

/// 归一化 SHA-256 输入：去掉可选的 "sha256:" 前缀并转小写；空串返回 null。
String? normalizeSha256Text(String? value) {
  if (value == null) return null;
  final normalized = value
      .trim()
      .toLowerCase()
      .replaceFirst(RegExp('^sha256:'), '')
      .trim();
  if (normalized.isEmpty) return null;
  return normalized;
}

bool isValidSha256(String value) {
  return value.length == 64 && value.contains(RegExp(r'^[0-9a-f]+$'));
}

String formatBytes(int? value) {
  if (value == null) return '--';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var size = value.toDouble();
  var unit = 0;
  while (size >= 1024 && unit < units.length - 1) {
    size /= 1024;
    unit += 1;
  }
  final precision = unit == 0 ? 0 : 1;
  return '${size.toStringAsFixed(precision)} ${units[unit]}';
}
