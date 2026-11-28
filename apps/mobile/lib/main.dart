import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'src/download_controller.dart';
import 'src/app_theme.dart';
import 'src/download_defaults.dart';
import 'src/download_task.dart';
import 'src/mobile_torrent.dart';
import 'src/mobile_credential_store.dart';
import 'src/mobile_background_service.dart';
import 'src/download_run_tracker.dart';
import 'src/download_location.dart';
import 'src/mobile_sftp_host_key.dart';
import 'src/mobile_update.dart';
import 'src/protocol_e2e_runner.dart';
import 'src/protocol.dart';
import 'src/ffi/fluxdown_ffi.dart';
import 'src/rust_queue_backend.dart';

const _protocolE2eAutoRun = bool.fromEnvironment('FLUXDOWN_E2E_AUTO_RUN');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await loadInstalledMobileVersion();
  // 作者: long
  // simulator 下载自检只在构建时显式打开，普通用户启动仍进入完整移动端界面。
  if (_protocolE2eAutoRun) {
    WidgetsFlutterBinding.ensureInitialized();
    runApp(const SizedBox.shrink());
    unawaited(_runProtocolE2eAndExit());
    return;
  }

  // 作者: long。首帧前恢复主题，避免深色偏好在启动时先闪现浅色页面。
  final themeMode = await loadMobileThemeMode();
  runApp(FluxDownMobileApp(initialThemeMode: themeMode));
}

Future<void> _runProtocolE2eAndExit() async {
  var exitStatus = 0;
  final startedAt = DateTime.now().toUtc();
  ProtocolE2eRunResult? runResult;
  Map<String, String>? fatal;
  IOSink? outputSink;
  void emitLine(String line) {
    stdout.writeln(line);
    outputSink?.writeln(line);
  }

  try {
    final outputPath = Platform.environment['FLUXDOWN_E2E_OUTPUT_PATH']?.trim();
    if (outputPath != null && outputPath.isNotEmpty) {
      final outputFile = File(outputPath);
      await outputFile.parent.create(recursive: true);
      outputSink = outputFile.openWrite(mode: FileMode.write);
    }

    runResult = await runProtocolE2e(emitLine: emitLine);
    if (runResult.failures.isNotEmpty) {
      exitStatus = 1;
    }
    emitLine(
      'FLUXDOWN_E2E_STATUS ${jsonEncode({'exitStatus': exitStatus, 'failures': runResult.failures})}',
    );
  } catch (error, stackTrace) {
    exitStatus = 1;
    fatal = {'error': error.toString(), 'stack': stackTrace.toString()};
    emitLine('FLUXDOWN_E2E_FATAL ${jsonEncode(fatal)}');
  } finally {
    if (Platform.isAndroid) {
      try {
        // 作者: long
        // Release APK 的 stdout 不一定进入 logcat；报告留在应用专属外部目录供 ADB 拉取，
        // 同时记录失败或致命异常，避免只凭应用退出状态误判协议验收结果。
        Directory? externalDir;
        try {
          externalDir = await getExternalStorageDirectory();
        } catch (_) {
          // 作者: long
          // Android 某些系统在首次安装时尚未准备好外部沙盒；退回应用私有目录仍要保留验收证据，
          // 不能因为报告路径暂时不可用而把已经完成的下载矩阵误报为失败。
        }
        final reportDir =
            externalDir ?? await getApplicationDocumentsDirectory();
        final reportFile = File(
          p.join(reportDir.path, 'fluxdown-e2e-report.json'),
        );
        await reportFile.writeAsString(
          jsonEncode({
            'schemaVersion': 1,
            'startedAt': startedAt.toIso8601String(),
            'finishedAt': DateTime.now().toUtc().toIso8601String(),
            'exitStatus': exitStatus,
            'results': runResult?.results ?? const [],
            'failures': runResult?.failures ?? const [],
            'fatal': fatal,
          }),
          flush: true,
        );
        emitLine('FLUXDOWN_E2E_REPORT ${reportFile.path}');
      } catch (error) {
        exitStatus = 1;
        emitLine('FLUXDOWN_E2E_REPORT_ERROR $error');
      }
    }
    await outputSink?.flush();
    await outputSink?.close();
    await stdout.flush();
    await stderr.flush();
    exit(exitStatus);
  }
}

const _outputFolderPreferenceKey = 'fluxdown.outputFolder';
const _queueConcurrencyPreferenceKey = 'fluxdown.queueConcurrency';
const _downloadThreadCountPreferenceKey = 'fluxdown.downloadThreadCount';
const _retryAttemptsPreferenceKey = 'fluxdown.retryAttempts';
const _speedLimitKbpsPreferenceKey = 'fluxdown.speedLimitKbps';
const _credentialReferencesPreferenceKey = 'fluxdown.credentialReferences';
const _sftpKnownHostsPreferenceKey = 'fluxdown.sftpKnownHosts';
const _maxDownloadSourceLength = 8192;
const _storageChannel = MethodChannel('dev.fluxdown.mobile/storage');

enum AppLanguage { zh, en }

enum QueueFilter { all, unfinished, ended, failed }

enum MobileHomeTab { tasks, settings }

class StorageStats {
  const StorageStats({required this.totalBytes, required this.freeBytes});

  final int totalBytes;
  final int freeBytes;

  int get usedBytes => (totalBytes - freeBytes).clamp(0, totalBytes).toInt();
}

Future<StorageStats?> loadStorageStats(String path) async {
  try {
    final result = await _storageChannel.invokeMapMethod<String, dynamic>(
      'getStorageStats',
      {'path': path},
    );
    if (result == null) return null;
    final totalBytes = _readInt(result['totalBytes']);
    final freeBytes = _readInt(result['freeBytes']);
    if (totalBytes == null || freeBytes == null || totalBytes <= 0) {
      return null;
    }
    return StorageStats(
      totalBytes: totalBytes,
      freeBytes: freeBytes.clamp(0, totalBytes).toInt(),
    );
  } catch (_) {
    return null;
  }
}

int? _readInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value?.toString() ?? '');
}

class AppStrings {
  const AppStrings._(this.language);

  final AppLanguage language;

  static const zh = AppStrings._(AppLanguage.zh);
  static const en = AppStrings._(AppLanguage.en);

  String get languageLabel => language == AppLanguage.zh ? '语言' : 'Language';
  String get chinese => '中文';
  String get english => 'English';
  String get appearance => language == AppLanguage.zh ? '外观' : 'Appearance';
  String get themeSetting => language == AppLanguage.zh ? '主题' : 'Theme';
  String themeModeLabel(ThemeMode mode) => switch (mode) {
    ThemeMode.dark => language == AppLanguage.zh ? '深色' : 'Dark',
    ThemeMode.light => language == AppLanguage.zh ? '浅色' : 'Light',
    ThemeMode.system => language == AppLanguage.zh ? '跟随系统' : 'System',
  };
  String get themeSaveFailed => language == AppLanguage.zh
      ? '主题设置未能保存，请重试。'
      : 'Could not save the theme. Please try again.';
  String get planned => language == AppLanguage.zh ? '规划中' : 'Planned';
  String get tabNew => language == AppLanguage.zh ? '新建' : 'New';
  String get tabQueue => language == AppLanguage.zh ? '任务' : 'Tasks';
  String get tabProtocols => language == AppLanguage.zh ? '协议' : 'Protocols';
  String get tabSettings => language == AppLanguage.zh ? '设置' : 'Settings';
  String get overview => language == AppLanguage.zh ? '概览' : 'Overview';
  String get newDownload =>
      language == AppLanguage.zh ? '新建下载' : 'New download';
  String get newTask => language == AppLanguage.zh ? '新建任务' : 'New task';
  String get createTask =>
      language == AppLanguage.zh ? '开始下载' : 'Start download';
  String get startDownload =>
      language == AppLanguage.zh ? '开始下载' : 'Start download';
  String get createFromClipboard =>
      language == AppLanguage.zh ? '从剪切板新建' : 'Create from clipboard';
  String get clipboardEmpty => language == AppLanguage.zh
      ? '剪切板没有可用下载链接。'
      : 'No usable link in clipboard.';
  String get scanQr => language == AppLanguage.zh ? '扫码' : 'Scan';
  String get scanQrTitle =>
      language == AppLanguage.zh ? '扫描下载码' : 'Scan download QR';
  String get scanQrPrompt =>
      language == AppLanguage.zh ? '将二维码放入取景框' : 'Place the QR code in frame';
  String get close => language == AppLanguage.zh ? '关闭' : 'Close';
  String get source => language == AppLanguage.zh ? '下载源' : 'Source';
  String get outputFolder =>
      language == AppLanguage.zh ? '保存位置' : 'Save location';
  String get fileName => language == AppLanguage.zh ? '文件名' : 'File name';
  String get fileNameOptional =>
      language == AppLanguage.zh ? '文件名（可选）' : 'File name (optional)';
  String get fileNameAutoHint => language == AppLanguage.zh
      ? '留空则按下载资源自动命名'
      : 'Leave empty to name it from the download resource';
  String get saveAsFileName =>
      language == AppLanguage.zh ? '另存为文件名' : 'Save as file name';
  String get savePath => language == AppLanguage.zh ? '保存路径' : 'Save path';
  String get selectTorrentFiles =>
      language == AppLanguage.zh ? '选择种子内容' : 'Select torrent files';
  String get selectTorrentFilesHint => language == AppLanguage.zh
      ? '这个种子包含多个文件，勾选本次要下载的内容。'
      : 'This torrent contains multiple files. Choose what to download.';
  String get torrentFolder =>
      language == AppLanguage.zh ? '任务文件夹' : 'Task folder';
  String get torrentFolderHint => language == AppLanguage.zh
      ? '种子和磁力链接按文件夹组织，勾选的文件会参与下载。'
      : 'Torrent and magnet tasks are organized as folders. Checked files are downloaded.';
  String get torrentFileList =>
      language == AppLanguage.zh ? '文件列表' : 'File list';
  String get selectedFile => language == AppLanguage.zh ? '已选择' : 'Selected';
  String get notSelectedFile =>
      language == AppLanguage.zh ? '未选择' : 'Not selected';
  String get selectAll => language == AppLanguage.zh ? '全选' : 'Select all';
  String get selectNone => language == AppLanguage.zh ? '全不选' : 'Select none';
  String get confirmSelection =>
      language == AppLanguage.zh ? '确认选择' : 'Confirm';
  String get confirm => language == AppLanguage.zh ? '确定' : 'OK';
  String torrentSelectedCount(int count) =>
      language == AppLanguage.zh ? '已选择 $count 项' : '$count selected';
  String get torrentSelectionRequired =>
      language == AppLanguage.zh ? '请至少选择一个文件。' : 'Select at least one file.';
  String get torrentMetadataLoading => language == AppLanguage.zh
      ? '正在读取种子文件列表...'
      : 'Reading torrent file list...';
  String get torrentMetadataFailed => language == AppLanguage.zh
      ? '无法读取这个种子的文件列表。'
      : 'Could not read this torrent file list.';
  String get storageTotal =>
      language == AppLanguage.zh ? '总磁盘容量' : 'Total storage';
  String get storageUsed =>
      language == AppLanguage.zh ? '已用磁盘容量' : 'Used storage';
  String get storageFree =>
      language == AppLanguage.zh ? '剩余磁盘容量' : 'Free storage';
  String get storageLoading =>
      language == AppLanguage.zh ? '正在读取存储容量...' : 'Reading storage...';
  String get storageUnavailable => language == AppLanguage.zh
      ? '无法读取这个路径的存储容量。'
      : 'Storage size is unavailable for this path.';
  String get torrentFileMetricsUnavailable => language == AppLanguage.zh
      ? '下载中数据由 libtorrent 管理'
      : 'Managed by libtorrent while downloading';
  String get downloadedSize =>
      language == AppLanguage.zh ? '已下载' : 'Downloaded';
  String get metadataDirectory =>
      language == AppLanguage.zh ? '资源目录' : 'Resource folder';
  String get resourceDetails =>
      language == AppLanguage.zh ? '资源详情' : 'Resource details';
  String get add => language == AppLanguage.zh ? '添加' : 'Add';
  String get queue => language == AppLanguage.zh ? '队列' : 'Queue';
  String get currentSource =>
      language == AppLanguage.zh ? '当前下载源' : 'Current source';
  String get concurrency => language == AppLanguage.zh ? '并发' : 'Parallel';
  String get settings => language == AppLanguage.zh ? '设置' : 'Settings';
  String get exitAppTitle => language == AppLanguage.zh ? '退出应用' : 'Exit app';
  String get exitAppMessage => language == AppLanguage.zh
      ? '确定要退出 FluxDown 吗？未完成的任务会保留在队列中。'
      : 'Exit FluxDown? Unfinished tasks will remain in the queue.';
  String get stayInApp => language == AppLanguage.zh ? '留在应用' : 'Stay';
  String get exitApp => language == AppLanguage.zh ? '退出' : 'Exit';
  String get downloadSettings =>
      language == AppLanguage.zh ? '下载设置' : 'Download settings';
  String get newTaskSettings =>
      language == AppLanguage.zh ? '新建任务' : 'New tasks';
  String get chooseFolder =>
      language == AppLanguage.zh ? '选择目录' : 'Choose folder';
  String get folderSelectionCancelled =>
      language == AppLanguage.zh ? '未选择目录。' : 'No folder selected.';
  String get folderSelected =>
      language == AppLanguage.zh ? '已更新下载目录。' : 'Download folder updated.';
  String get folderSelectionFailed => language == AppLanguage.zh
      ? '无法选择这个目录。'
      : 'Could not select that folder.';
  String get concurrencySetting =>
      language == AppLanguage.zh ? '最大并发' : 'Max concurrency';
  String get concurrencySettingHint =>
      language == AppLanguage.zh ? '同时运行任务数' : 'Active tasks at the same time';
  String get downloadThreadsSetting =>
      language == AppLanguage.zh ? '最大下载线程' : 'Max download threads';
  String get downloadThreadsHint =>
      language == AppLanguage.zh ? '单任务线程数' : 'Threads per task';
  String get retryAttemptsSetting =>
      language == AppLanguage.zh ? '自动重试数' : 'Automatic retries';
  String get retryAttemptsHint => language == AppLanguage.zh
      ? '失败重试 0-10，默认 3，0 不重试'
      : '0-10 retries, default 3; 0 disables';
  String get speedLimitSetting =>
      language == AppLanguage.zh ? '最大下载网速' : 'Max download speed';
  String get speedLimitHint =>
      language == AppLanguage.zh ? 'MB/s，留空不限速' : 'MB/s, blank means unlimited';
  String get credentialSettings =>
      language == AppLanguage.zh ? '安全凭据' : 'Secure credentials';
  String get credentialSettingsHint => language == AppLanguage.zh
      ? '密码或 SFTP 私钥只保存到系统安全存储，任务仅引用名称'
      : 'Passwords and SFTP keys stay in secure storage; tasks keep only a reference';
  String get addCredential =>
      language == AppLanguage.zh ? '添加凭据' : 'Add credential';
  String get noCredentials => language == AppLanguage.zh
      ? '尚未保存凭据，可为 HTTP、FTP、SFTP 等任务复用。'
      : 'No credentials saved yet. Reuse them for HTTP, FTP, SFTP and similar tasks.';
  String get credentialReference =>
      language == AppLanguage.zh ? '凭据引用' : 'Credential reference';
  String get credentialUsername =>
      language == AppLanguage.zh ? '用户名' : 'Username';
  String get credentialPassword =>
      language == AppLanguage.zh ? '密码' : 'Password';
  String get credentialAuthType =>
      language == AppLanguage.zh ? '认证方式' : 'Authentication';
  String get credentialPasswordAuth =>
      language == AppLanguage.zh ? '用户名和密码' : 'Username and password';
  String get credentialPrivateKeyAuth =>
      language == AppLanguage.zh ? 'SFTP 私钥' : 'SFTP private key';
  String get credentialPrivateKey =>
      language == AppLanguage.zh ? '私钥内容（PEM）' : 'Private key (PEM)';
  String get credentialPassphrase => language == AppLanguage.zh
      ? '私钥口令（可选）'
      : 'Private key passphrase (optional)';
  String get credentialPrivateKeyRequired => language == AppLanguage.zh
      ? '请输入 SFTP 私钥内容。'
      : 'Enter the SFTP private key.';
  String get credentialPrivateKeyOnlySftp => language == AppLanguage.zh
      ? 'SFTP 私钥凭据只能用于 SFTP 任务。'
      : 'SFTP private-key credentials can only be used with SFTP tasks.';
  String get credentialSave =>
      language == AppLanguage.zh ? '保存凭据' : 'Save credential';
  String get credentialDelete =>
      language == AppLanguage.zh ? '删除凭据' : 'Delete credential';
  String get credentialCancel => language == AppLanguage.zh ? '取消' : 'Cancel';
  String get credentialNone =>
      language == AppLanguage.zh ? '不使用凭据' : 'No credential';
  String get credentialReferenceRequired =>
      language == AppLanguage.zh ? '请输入凭据引用。' : 'Enter a credential reference.';
  String get credentialUsernameRequired =>
      language == AppLanguage.zh ? '请输入用户名。' : 'Enter a username.';
  String get credentialSaved =>
      language == AppLanguage.zh ? '凭据已保存。' : 'Credential saved.';
  String get credentialDeleted =>
      language == AppLanguage.zh ? '凭据已删除。' : 'Credential deleted.';
  String get credentialDeleteTitle =>
      language == AppLanguage.zh ? '删除凭据' : 'Delete credential';
  String credentialDeleteMessage(String reference) => language == AppLanguage.zh
      ? '确定删除“$reference”吗？使用该引用的任务将在下次运行时提示凭据不可用。'
      : 'Delete “$reference”? Tasks using it will fail with a missing credential on the next run.';
  String get credentialUnavailable => language == AppLanguage.zh
      ? '凭据引用不存在或无法解密。'
      : 'The credential reference is missing or cannot be decrypted.';
  String get credentialUnsupportedProtocol => language == AppLanguage.zh
      ? '该协议不支持凭据引用，请移除凭据或直接在链接中提供认证信息。'
      : 'This protocol does not support credential references. Remove the reference or provide authentication in the URL.';
  String get sftpHostKeySettings =>
      language == AppLanguage.zh ? 'SFTP 主机密钥' : 'SFTP host keys';
  String get sftpHostKeyHint => language == AppLanguage.zh
      ? '导入 known_hosts 后只接受已登记的主机指纹'
      : 'Import known_hosts to accept only registered host fingerprints';
  String get sftpHostKeyConfigured =>
      language == AppLanguage.zh ? '已配置主机密钥' : 'Host keys configured';
  String get sftpHostKeyNotConfigured => language == AppLanguage.zh
      ? '未配置，默认接受 SSH 库的连接'
      : 'Not configured; SSH library defaults apply';
  String get importKnownHosts =>
      language == AppLanguage.zh ? '导入 known_hosts' : 'Import known_hosts';
  String get clearKnownHosts =>
      language == AppLanguage.zh ? '清除主机密钥' : 'Clear host keys';
  String get knownHostsSelected =>
      language == AppLanguage.zh ? 'SFTP 主机密钥已更新。' : 'SFTP host keys updated.';
  String get knownHostsCleared =>
      language == AppLanguage.zh ? 'SFTP 主机密钥已清除。' : 'SFTP host keys cleared.';
  String get knownHostsInvalid => language == AppLanguage.zh
      ? '文件中没有可用的 OpenSSH known_hosts 主机密钥。'
      : 'The file contains no usable OpenSSH known_hosts entries.';
  String get knownHostsSelectionFailed => language == AppLanguage.zh
      ? '无法读取 known_hosts 文件。'
      : 'Could not read the known_hosts file.';
  String get currentVersion =>
      language == AppLanguage.zh ? '当前版本' : 'Current version';
  String get checkForUpdates =>
      language == AppLanguage.zh ? '检查更新' : 'Check for updates';
  String get checkingForUpdates =>
      language == AppLanguage.zh ? '正在检查更新...' : 'Checking for updates...';
  String get alreadyLatestVersion =>
      language == AppLanguage.zh ? '已是最新版本' : 'You are up to date';
  String latestVersionFound(String version) => language == AppLanguage.zh
      ? '找到最新版本 $version'
      : 'Latest version $version is available';
  String get downloadUpdate =>
      language == AppLanguage.zh ? '下载更新' : 'Download update';
  String get openDownloadPage =>
      language == AppLanguage.zh ? '打开下载页' : 'Open download page';
  String get updateCheckFailed => language == AppLanguage.zh
      ? '检查更新失败，请稍后重试。'
      : 'Could not check for updates. Please try again later.';
  String get updateApkUnavailable => language == AppLanguage.zh
      ? '暂未找到 Android 安装包，请打开下载页查看可用资源。'
      : 'No Android package was found. Open the download page to see available assets.';
  String get updateNotes =>
      language == AppLanguage.zh ? '更新说明' : 'Release notes';
  String get openDownloadPageFailed => language == AppLanguage.zh
      ? '无法打开下载页，请稍后重试。'
      : 'Could not open the download page. Please try again later.';
  String get hlsVariantSetting =>
      language == AppLanguage.zh ? 'HLS 清晰度编号' : 'HLS variant index';
  String get hlsVariantHint => language == AppLanguage.zh
      ? '主播放列表从 0 开始；留空使用第一个'
      : 'Zero-based master playlist index; blank uses the first';
  String get hlsKeepTsSetting =>
      language == AppLanguage.zh ? '保留 HLS 原始 TS' : 'Keep HLS transport stream';
  String get hlsVariantInvalid => language == AppLanguage.zh
      ? 'HLS 清晰度编号必须是大于等于 0 的整数。'
      : 'HLS variant index must be a non-negative integer.';
  String retryAttemptsValue(int count) {
    if (count == 0) {
      return language == AppLanguage.zh ? '关闭' : 'Off';
    }
    return language == AppLanguage.zh ? '$count 次' : '$count times';
  }

  String speedLimitValue(int kbps) {
    if (kbps <= 0) {
      return language == AppLanguage.zh ? '不限速' : 'Unlimited';
    }
    if (kbps < 1024) {
      return '$kbps KB/s';
    }
    final mbps = kbps / 1024;
    final value = mbps == mbps.roundToDouble()
        ? mbps.toStringAsFixed(0)
        : mbps.toStringAsFixed(1);
    return '$value MB/s';
  }

  String get autoStartAddedTasks =>
      language == AppLanguage.zh ? '添加后自动开始' : 'Auto-start after adding';
  String get autoStartAddedTasksHint => language == AppLanguage.zh
      ? '新任务入队后立即启动，适合单个链接快速下载。'
      : 'Starts a new task immediately after it is added.';
  String taskCount(int count) =>
      language == AppLanguage.zh ? '$count 个任务' : '$count tasks';
  String get queueAll => language == AppLanguage.zh ? '全部' : 'All';
  String get queueUnfinished =>
      language == AppLanguage.zh ? '未完成' : 'Unfinished';
  String get queueEnded => language == AppLanguage.zh ? '已结束' : 'Ended';
  String get queueFailed => language == AppLanguage.zh ? '失败' : 'Failed';
  String get noQueuedTasks =>
      language == AppLanguage.zh ? '等待添加任务' : 'Waiting for tasks';
  String get noQueuedTasksHint => language == AppLanguage.zh
      ? '添加下载源后会出现在这里。'
      : 'Added downloads will appear here.';
  String get running => language == AppLanguage.zh ? '运行中' : 'Running';
  String get runQueue => language == AppLanguage.zh ? '运行队列' : 'Run queue';
  String get remove => language == AppLanguage.zh ? '删除' : 'Remove';
  String get pause => language == AppLanguage.zh ? '暂停' : 'Pause';
  String get resume => language == AppLanguage.zh ? '继续' : 'Resume';
  String get start => language == AppLanguage.zh ? '开始' : 'Start';
  String get waitingStart =>
      language == AppLanguage.zh ? '等待启动' : 'Waiting to start';
  String get queuedAt => language == AppLanguage.zh ? '加入队列' : 'Queued';
  String get handedOffAt => language == AppLanguage.zh ? '移交时间' : 'Handed off';
  String get failedAt => language == AppLanguage.zh ? '失败时间' : 'Failed';
  String get realTimeProgress =>
      language == AppLanguage.zh ? '实时进度' : 'Live progress';
  String get realTimeSpeed =>
      language == AppLanguage.zh ? '实时速度' : 'Live speed';
  String get startTime => language == AppLanguage.zh ? '开始时间' : 'Start time';
  String get endTime => language == AppLanguage.zh ? '结束时间' : 'End time';
  String get averageSpeed =>
      language == AppLanguage.zh ? '平均速度' : 'Average speed';
  String get errorMessage =>
      language == AppLanguage.zh ? '错误信息' : 'Error message';
  String get totalElapsed => language == AppLanguage.zh ? '共计耗时' : 'Elapsed';
  String get taskActions =>
      language == AppLanguage.zh ? '任务操作' : 'Task actions';
  String get copyDownloadLink =>
      language == AppLanguage.zh ? '复制下载链接' : 'Copy download link';
  String get copiedDownloadLink =>
      language == AppLanguage.zh ? '已复制下载链接。' : 'Download link copied.';
  String get properties => language == AppLanguage.zh ? '属性' : 'Properties';
  String get openFile => language == AppLanguage.zh ? '显示文件' : 'Show file';
  String get shareFile => language == AppLanguage.zh ? '分享' : 'Share';
  String get retry => language == AppLanguage.zh ? '重试' : 'Retry';
  String get redownload => language == AppLanguage.zh ? '重新下载' : 'Redownload';
  String get fileNotFound =>
      language == AppLanguage.zh ? '未找到下载文件。' : 'Downloaded file not found.';
  String get openFileFailed =>
      language == AppLanguage.zh ? '无法打开文件。' : 'Could not open file.';
  String get shareFileFailed =>
      language == AppLanguage.zh ? '无法分享文件。' : 'Could not share file.';
  String get sourceLink => language == AppLanguage.zh ? '下载链接' : 'Source';
  String get outputPath => language == AppLanguage.zh ? '文件路径' : 'File path';
  String get fileSize => language == AppLanguage.zh ? '文件大小' : 'File size';
  String get fileFormat => language == AppLanguage.zh ? '文件格式' : 'File format';
  String get torrentFileProgressHint => language == AppLanguage.zh
      ? '文件级进度按实际写入数据统计，速度为当前采样值'
      : 'File progress uses written data; speed is sampled locally';
  String get unknownFileFormat => language == AppLanguage.zh ? '未知' : 'Unknown';
  String get protocol => language == AppLanguage.zh ? '协议' : 'Protocol';
  String get sourceRequired =>
      language == AppLanguage.zh ? '下载源不能为空。' : 'Source is required.';
  String get sourceUnsupported => language == AppLanguage.zh
      ? '暂不支持这个下载源，请使用 HTTP、HLS、Torrent、Magnet 等受支持链接。'
      : 'This source is not supported. Use an HTTP, HLS, Torrent, Magnet, or other supported link.';
  String get sourceTooLong => language == AppLanguage.zh
      ? '下载源过长，最多支持 8192 个字符。'
      : 'The download source is too long. It must be 8192 characters or fewer.';
  String get qrSourceUnsupported => language == AppLanguage.zh
      ? '二维码内容不是受支持的下载链接。'
      : 'The QR code does not contain a supported download link.';
  String get qrSourceTooLong => language == AppLanguage.zh
      ? '二维码内容过长，无法作为下载链接。'
      : 'The QR code content is too long to use as a download link.';
  String get scannerUnavailable => language == AppLanguage.zh
      ? '无法访问摄像头，请检查权限后重试。'
      : 'The camera is unavailable. Check permission and try again.';
  String get sha256Invalid => language == AppLanguage.zh
      ? 'SHA-256 需要是 64 位十六进制。'
      : 'SHA-256 must be 64 hex characters.';
  String get outputFolderSettingRequired => language == AppLanguage.zh
      ? '请先在设置页选择下载目录。'
      : 'Choose a download folder in Settings first.';
  String queueComplete(int finished, int failed) => language == AppLanguage.zh
      ? '队列完成：$finished 个完成，$failed 个失败。'
      : 'Queue complete: $finished finished, $failed failed.';

  String backendLabel(String protocol) {
    if (protocol == 'unknown') return planned;
    if (protocol == 'ed2k') {
      return language == AppLanguage.zh ? '移动端移交' : 'Mobile handoff';
    }
    return language == AppLanguage.zh ? '移动端内建' : 'Built-in mobile';
  }

  String stateLabel(DownloadState state) {
    return switch (state) {
      DownloadState.queued => language == AppLanguage.zh ? '排队中' : 'queued',
      DownloadState.running => language == AppLanguage.zh ? '下载中' : 'running',
      DownloadState.paused => language == AppLanguage.zh ? '已暂停' : 'paused',
      DownloadState.handedOff =>
        language == AppLanguage.zh ? '已移交' : 'handed off',
      DownloadState.finished => language == AppLanguage.zh ? '已完成' : 'finished',
      DownloadState.failed => language == AppLanguage.zh ? '失败' : 'failed',
    };
  }
}

int clampQueueConcurrency(int value) =>
    value.clamp(minQueueConcurrency, maxQueueConcurrency).toInt();

int clampDownloadThreadCount(int value) =>
    value.clamp(minDownloadThreadCount, maxDownloadThreadCount).toInt();

int clampRetryAttempts(int value) =>
    value.clamp(minRetryAttempts, maxRetryAttempts).toInt();

int? parseBoundedInteger(String value, {required int min, required int max}) {
  final parsed = int.tryParse(value.trim());
  if (parsed == null) return null;
  return parsed.clamp(min, max).toInt();
}

int? parseSpeedLimitInputKbps(String value) {
  final normalized = value.trim().replaceAll(',', '.');
  if (normalized.isEmpty) return 0;
  final mbps = double.tryParse(normalized);
  if (mbps == null || mbps < 0) return null;
  if (mbps == 0) return 0;
  return (mbps * 1024).round().clamp(1, 1 << 53).toInt();
}

String speedLimitInputValue(int kbps) {
  if (kbps <= 0) return '';
  final mbps = kbps / 1024;
  return mbps == mbps.roundToDouble()
      ? mbps.toStringAsFixed(0)
      : mbps.toStringAsFixed(2).replaceFirst(RegExp(r'0+$'), '');
}

String _formatDateTime(DateTime? value) {
  if (value == null) return '--';
  final local = value.toLocal();
  final now = DateTime.now();
  final time =
      '${_twoDigits(local.hour)}:${_twoDigits(local.minute)}:${_twoDigits(local.second)}';
  if (local.year == now.year &&
      local.month == now.month &&
      local.day == now.day) {
    return time;
  }
  if (local.year == now.year) {
    return '${_twoDigits(local.month)}-${_twoDigits(local.day)} $time';
  }
  return '${local.year}-${_twoDigits(local.month)}-${_twoDigits(local.day)} $time';
}

String _formatDuration(Duration? value) {
  if (value == null) return '--';
  final duration = value.isNegative ? Duration.zero : value;
  final hours = duration.inHours;
  final minutes = duration.inMinutes.remainder(60);
  final seconds = duration.inSeconds.remainder(60);
  if (hours > 0) {
    return '${_twoDigits(hours)}:${_twoDigits(minutes)}:${_twoDigits(seconds)}';
  }
  return '${_twoDigits(minutes)}:${_twoDigits(seconds)}';
}

String _formatSpeed(int bytesPerSecond) {
  if (bytesPerSecond <= 0) return '--';
  return '${formatBytes(bytesPerSecond)}/s';
}

int _visibleSpeedBytesPerSecond(DownloadTask task) {
  if (task.state == DownloadState.running) {
    return task.currentSpeedBytesPerSecond;
  }
  return task.averageSpeedBytesPerSecond;
}

String _speedTooltip(AppStrings strings, DownloadTask task) {
  return task.state == DownloadState.running
      ? strings.realTimeSpeed
      : strings.averageSpeed;
}

String _twoDigits(int value) => value.toString().padLeft(2, '0');

String protocolLabel(String protocol) {
  if (protocol == 'unknown') return 'Unknown';
  return protocol.toUpperCase();
}

bool supportsMobileCredentialProtocol(String protocol) {
  return const {
    'http',
    'https',
    'webdav',
    'webdavs',
    'ftp',
    'ftps',
    'sftp',
    'smb',
  }.contains(protocol);
}

class FluxDownMobileApp extends StatefulWidget {
  const FluxDownMobileApp({
    this.initialThemeMode = ThemeMode.system,
    super.key,
  });

  final ThemeMode initialThemeMode;

  @override
  State<FluxDownMobileApp> createState() => _FluxDownMobileAppState();
}

class _FluxDownMobileAppState extends State<FluxDownMobileApp> {
  var language = AppLanguage.zh;
  late ThemeMode themeMode = widget.initialThemeMode;

  Future<void> _changeThemeMode(ThemeMode value) async {
    // 作者: long。保存成功才切换，重建主题时保留原有下载控制器和当前页面。
    await saveMobileThemeMode(value);
    if (!mounted) return;
    setState(() => themeMode = value);
  }

  @override
  Widget build(BuildContext context) {
    final strings = language == AppLanguage.zh ? AppStrings.zh : AppStrings.en;

    return MaterialApp(
      title: 'FluxDown',
      debugShowCheckedModeBanner: false,
      locale: language == AppLanguage.zh
          ? const Locale('zh', 'CN')
          : const Locale('en'),
      theme: fluxDownTheme(Brightness.light),
      darkTheme: fluxDownTheme(Brightness.dark),
      themeMode: themeMode,
      builder: (context, child) {
        final dark = Theme.of(context).brightness == Brightness.dark;
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
              .copyWith(
                statusBarColor: Colors.transparent,
                systemNavigationBarColor: Theme.of(
                  context,
                ).scaffoldBackgroundColor,
                systemNavigationBarIconBrightness: dark
                    ? Brightness.light
                    : Brightness.dark,
              ),
          child: child!,
        );
      },
      home: DownloadHome(
        strings: strings,
        language: language,
        themeMode: themeMode,
        onThemeModeChanged: _changeThemeMode,
        onLanguageChanged: (value) {
          setState(() {
            language = value;
          });
        },
      ),
    );
  }
}

class DownloadHome extends StatefulWidget {
  const DownloadHome({
    required this.strings,
    required this.language,
    required this.onLanguageChanged,
    required this.themeMode,
    required this.onThemeModeChanged,
    super.key,
  });

  final AppStrings strings;
  final AppLanguage language;
  final ValueChanged<AppLanguage> onLanguageChanged;
  final ThemeMode themeMode;
  final Future<void> Function(ThemeMode) onThemeModeChanged;

  @override
  State<DownloadHome> createState() => _DownloadHomeState();
}

class _DownloadHomeState extends State<DownloadHome>
    with WidgetsBindingObserver {
  final outputController = TextEditingController();
  late DownloadController controller;
  late MobileCredentialVault credentialVault;
  var loading = true;
  String? loadError;
  var queueConcurrency = defaultQueueConcurrency;
  var downloadThreadCount = defaultDownloadThreadCount;
  var retryAttempts = defaultRetryAttempts;
  var speedLimitKbps = 0;
  StorageStats? settingsStorageStats;
  var settingsStorageLoading = false;
  var settingsStorageUnavailable = false;
  var settingsStorageRequestId = 0;
  var credentialReferences = <String>[];
  String? sftpKnownHosts;
  var queueFilter = QueueFilter.all;
  var currentTab = MobileHomeTab.tasks;
  var updateChecking = false;
  var _exitDialogShowing = false;
  var _backgroundExpired = false;
  final backgroundService = MobileBackgroundService();
  late final _runTracker = DownloadRunTracker(backgroundService);

  AppStrings get strings => widget.strings;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    backgroundService.setExpirationHandler(() async {
      _backgroundExpired = true;
      if (loading) return;
      // 作者: long。系统即将挂起时先停止后续调度，再持久化排队/运行任务为暂停，避免界面长期显示假运行。
      final pending = controller.tasks
          .where(
            (task) =>
                task.state == DownloadState.queued ||
                task.state == DownloadState.running,
          )
          .map((task) => task.id)
          .toList();
      for (final id in pending) {
        await controller.pause(id);
      }
    });
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    backgroundService.setExpirationHandler(null);
    unawaited(backgroundService.stop());
    outputController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      unawaited(backgroundService.beginIosBackgroundWindow());
      return;
    }
    if (state == AppLifecycleState.resumed) {
      _backgroundExpired = false;
      unawaited(backgroundService.endIosBackgroundWindow());
      _scheduleQueue();
    }
  }

  Future<void> _load() async {
    if (mounted) {
      setState(() {
        loading = true;
        loadError = null;
      });
    }
    try {
      await _loadState();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        loadError = '无法读取任务或设置。原数据已保留，请检查存储空间；若队列文件损坏，请先备份后恢复。';
      });
    }
  }

  Future<void> _loadState() async {
    await DownloadLocation.restoreAccess();
    final documents = await getApplicationDocumentsDirectory();
    credentialVault = MobileCredentialStore();
    RustQueueBackend? rustBackend;
    try {
      // 作者: long
      // 正式入口优先使用可用的 Rust 队列；动态库未随本地构建打包时保留 Dart 回退，
      // 让 Debug 开发和未配置 FFI 的设备仍能正常下载。
      final core = FluxDownCoreFfi.open();
      rustBackend = RustQueueBackend(
        core: core,
        storePath: p.join(documents.path, 'fluxdown', 'rust-queue.json'),
      );
    } on Object {
      rustBackend = null;
    }
    controller = DownloadController(
      onChanged: _refresh,
      rustBackend: rustBackend,
      credentialVault: credentialVault,
      rustQueuePath: p.join(documents.path, 'fluxdown', 'rust-queue.json'),
    );
    final preferences = await SharedPreferences.getInstance();
    final savedCredentialReferences =
        preferences
            .getStringList(_credentialReferencesPreferenceKey)
            ?.map((value) => value.trim())
            .where((value) => value.isNotEmpty && value.length <= 128)
            .toSet()
            .toList()
          ?..sort();
    outputController.text =
        preferences.getString(_outputFolderPreferenceKey) ??
        '${documents.path}/downloads';
    unawaited(refreshSettingsStorageStats());
    final savedConcurrency = preferences.getInt(_queueConcurrencyPreferenceKey);
    final savedThreadCount = preferences.getInt(
      _downloadThreadCountPreferenceKey,
    );
    final savedRetryAttempts = preferences.getInt(_retryAttemptsPreferenceKey);
    final savedSpeedLimit = preferences.getInt(_speedLimitKbpsPreferenceKey);
    final savedSftpKnownHosts = preferences.getString(
      _sftpKnownHostsPreferenceKey,
    );
    controller.setSftpKnownHosts(savedSftpKnownHosts);
    await controller.load();
    if (!mounted) return;
    setState(() {
      queueConcurrency = savedConcurrency == null
          ? defaultQueueConcurrency
          : clampQueueConcurrency(savedConcurrency);
      downloadThreadCount = savedThreadCount == null
          ? defaultDownloadThreadCount
          : clampDownloadThreadCount(savedThreadCount);
      retryAttempts = savedRetryAttempts == null
          ? defaultRetryAttempts
          : clampRetryAttempts(savedRetryAttempts);
      speedLimitKbps = savedSpeedLimit == null
          ? 0
          : savedSpeedLimit.clamp(0, 1 << 53).toInt();
      credentialReferences = savedCredentialReferences ?? <String>[];
      sftpKnownHosts = savedSftpKnownHosts?.trim().isEmpty == true
          ? null
          : savedSftpKnownHosts?.trim();
      loading = false;
    });
    _scheduleQueue();
  }

  void _refresh() {
    if (mounted) {
      setState(() {});
    }
    unawaited(_updateBackgroundNotification());
  }

  Future<bool> createTask({
    required String source,
    required String outputFolder,
    String? fileName,
    String? torrentName,
    List<TorrentFileEntry> torrentFiles = const [],
    List<int>? selectedTorrentFileIndexes,
    String? expectedSha256,
    String? credentialRef,
    int? hlsVariantIndex,
    bool hlsKeepTransportStream = false,
  }) async {
    final normalizedSource = source.trim();
    final output = outputFolder.trim();
    if (normalizedSource.isEmpty) {
      _showSnack(strings.sourceRequired);
      return false;
    }
    if (normalizedSource.length > _maxDownloadSourceLength) {
      _showSnack(strings.sourceTooLong);
      return false;
    }
    final detectedProtocol = detectProtocol(normalizedSource);
    if (detectedProtocol == 'unknown') {
      _showSnack(strings.sourceUnsupported);
      return false;
    }
    if (output.isEmpty) {
      _showSnack(strings.outputFolderSettingRequired);
      return false;
    }
    if (credentialRef?.trim().isNotEmpty == true &&
        !supportsMobileCredentialProtocol(detectedProtocol)) {
      _showSnack(strings.credentialUnsupportedProtocol);
      return false;
    }
    if (credentialRef?.trim().isNotEmpty == true) {
      final credential = await credentialVault.getCredential(credentialRef!);
      if (credential?.usesPrivateKey == true && detectedProtocol != 'sftp') {
        _showSnack(strings.credentialPrivateKeyOnlySftp);
        return false;
      }
    }

    await controller.add(
      source: normalizedSource,
      outputFolder: output,
      fileName: fileName,
      torrentName: torrentName,
      torrentFiles: torrentFiles,
      selectedTorrentFileIndexes: selectedTorrentFileIndexes,
      expectedSha256: expectedSha256,
      credentialRef: credentialRef,
      hlsVariantIndex: hlsVariantIndex,
      hlsKeepTransportStream: hlsKeepTransportStream,
    );
    setState(() {
      queueFilter = QueueFilter.all;
    });
    _scheduleQueue();
    return true;
  }

  void _scheduleQueue() {
    if (loading || _backgroundExpired) return;
    unawaited(
      _runTracker
          .run(
            () => controller.runQueued(
              concurrency: queueConcurrency,
              maxRetries: retryAttempts,
              speedLimitKbps: speedLimitKbps,
              threadCount: downloadThreadCount,
              onTorrentMetadata: selectTorrentFiles,
            ),
          )
          .then<void>((_) {})
          .catchError((Object error) {
            if (mounted) _showSnack('队列启动失败，请重试');
          }),
    );
  }

  Future<void> _updateBackgroundNotification() async {
    if (!_runTracker.isActive || loading) return;
    final tasks = controller.tasks;
    final total = tasks
        .where((task) => task.state != DownloadState.handedOff)
        .length;
    final running = tasks
        .where((task) => task.state == DownloadState.running)
        .length;
    final finished = tasks
        .where((task) => task.state == DownloadState.finished)
        .length;
    final bytesTotal = tasks.fold<int>(
      0,
      (sum, task) => sum + (task.totalBytes ?? 0),
    );
    final bytesDone = tasks.fold<int>(
      0,
      (sum, task) => sum + task.downloadedBytes,
    );
    final progress = bytesTotal <= 0 ? 0 : ((bytesDone * 100) ~/ bytesTotal);
    await backgroundService.update(
      runningTasks: running,
      finishedTasks: finished,
      totalTasks: total,
      progressPercent: progress,
    );
  }

  void showNewTaskDialog() {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => NewTaskDialog(
        strings: strings,
        defaultOutputFolder: outputController.text,
        onPickOutputFolder: pickOutputFolderForNewTask,
        onReadClipboard: readClipboardSource,
        onScanQr: scanQrSource,
        onLoadStorageStats: loadStorageStats,
        onInspectTorrentMetadata: inspectTorrentMetadataFromSource,
        onCreate: createTask,
        credentialReferences: credentialReferences,
        onCreateWithCredential: createTask,
      ),
    );
  }

  Future<void> checkForUpdates() async {
    if (updateChecking || !mounted) return;
    setState(() {
      updateChecking = true;
    });
    try {
      final report = await MobileUpdateChecker().check();
      if (!mounted) return;
      setState(() {
        updateChecking = false;
      });
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => MobileUpdateResultDialog(
          strings: strings,
          report: report,
          onDownloadUpdate: report.downloadUrl == null
              ? null
              : () {
                  Navigator.of(dialogContext).pop();
                  unawaited(_openUpdateUrl(report.downloadUrl!));
                },
          onOpenDownloadPage: () {
            Navigator.of(dialogContext).pop();
            unawaited(_openUpdateUrl(report.releaseUrl));
          },
        ),
      );
    } on MobileUpdateException catch (error) {
      if (!mounted) return;
      setState(() {
        updateChecking = false;
      });
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(
            strings.checkForUpdates,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w400),
          ),
          content: Text(
            error.message,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w400),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(strings.confirm),
            ),
          ],
        ),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        updateChecking = false;
      });
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(
            strings.checkForUpdates,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w400),
          ),
          content: Text(
            strings.updateCheckFailed,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w400),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(strings.confirm),
            ),
          ],
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          updateChecking = false;
        });
      }
    }
  }

  Future<void> _openUpdateUrl(String value) async {
    final uri = Uri.tryParse(value);
    if (uri == null ||
        uri.scheme != 'https' ||
        !await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      if (mounted) _showSnack(strings.openDownloadPageFailed);
    }
  }

  Future<String?> readClipboardSource() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final value = data?.text?.trim();
    return value == null || value.isEmpty ? null : value;
  }

  Future<String?> scanQrSource() async {
    final scanned = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => QrScannerPage(strings: strings)),
    );
    if (!mounted || scanned == null) return null;
    final normalized = scanned.trim();
    // 作者: long
    // 二维码可能携带任意文本或超长载荷；先在扫描边界筛掉无效内容，避免把未知 scheme
    // 或恶意大字符串带入新建弹框和任务队列，后续粘贴/手输仍由创建流程再次校验。
    if (normalized.length > _maxDownloadSourceLength) {
      _showSnack(strings.qrSourceTooLong);
      return null;
    }
    if (normalized.isEmpty || detectProtocol(normalized) == 'unknown') {
      _showSnack(strings.qrSourceUnsupported);
      return null;
    }
    return normalized;
  }

  Future<String?> pickOutputFolderForNewTask() async {
    try {
      return await DownloadLocation.pick(strings.chooseFolder);
    } catch (_) {
      if (mounted) {
        _showSnack(strings.folderSelectionFailed);
      }
      return null;
    }
  }

  Future<void> pickOutputFolder() async {
    try {
      final selected = await DownloadLocation.pick(strings.chooseFolder);
      if (!mounted) return;
      if (selected == null || selected.trim().isEmpty) {
        _showSnack(strings.folderSelectionCancelled);
        return;
      }
      final normalized = selected.trim();
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(_outputFolderPreferenceKey, normalized);
      outputController.text = normalized;
      await refreshSettingsStorageStats();
      _showSnack(strings.folderSelected);
    } catch (_) {
      if (mounted) {
        _showSnack(strings.folderSelectionFailed);
      }
    }
  }

  Future<void> refreshSettingsStorageStats() async {
    final requestId = ++settingsStorageRequestId;
    final path = outputController.text.trim();
    if (mounted) {
      setState(() {
        settingsStorageLoading = true;
        settingsStorageUnavailable = false;
      });
    }
    final stats = path.isEmpty ? null : await loadStorageStats(path);
    if (!mounted || requestId != settingsStorageRequestId) return;
    setState(() {
      settingsStorageStats = stats;
      settingsStorageLoading = false;
      settingsStorageUnavailable = stats == null;
    });
  }

  Future<void> setQueueConcurrency(int value) async {
    final normalized = clampQueueConcurrency(value);
    setState(() {
      queueConcurrency = normalized;
    });
    final preferences = await SharedPreferences.getInstance();
    await preferences.setInt(_queueConcurrencyPreferenceKey, normalized);
    _scheduleQueue();
  }

  Future<void> setThemeMode(ThemeMode value) async {
    try {
      await widget.onThemeModeChanged(value);
    } catch (_) {
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(strings.themeSetting),
          content: Text(strings.themeSaveFailed),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(strings.confirm),
            ),
          ],
        ),
      );
    }
  }

  Future<void> setDownloadThreadCount(int value) async {
    final normalized = clampDownloadThreadCount(value);
    setState(() {
      downloadThreadCount = normalized;
    });
    final preferences = await SharedPreferences.getInstance();
    await preferences.setInt(_downloadThreadCountPreferenceKey, normalized);
  }

  Future<void> setRetryAttempts(int value) async {
    final normalized = clampRetryAttempts(value);
    setState(() {
      retryAttempts = normalized;
    });
    final preferences = await SharedPreferences.getInstance();
    await preferences.setInt(_retryAttemptsPreferenceKey, normalized);
  }

  Future<void> setSpeedLimitKbps(int value) async {
    final normalized = value.clamp(0, 1 << 53).toInt();
    setState(() {
      speedLimitKbps = normalized;
    });
    final preferences = await SharedPreferences.getInstance();
    await preferences.setInt(_speedLimitKbpsPreferenceKey, normalized);
  }

  Future<void> addCredential() async {
    final value = await showDialog<MobileCredentialDraft>(
      context: context,
      builder: (_) => MobileCredentialEditorDialog(strings: strings),
    );
    if (!mounted || value == null) return;
    try {
      await credentialVault.setCredential(
        value.reference,
        value.privateKeyPem?.trim().isNotEmpty == true
            ? MobileCredential.privateKey(
                username: value.username,
                privateKeyPem: value.privateKeyPem!.trim(),
                passphrase: value.passphrase,
              )
            : MobileCredential(
                username: value.username,
                password: value.password,
              ),
      );
      final next = {...credentialReferences, value.reference}.toList()..sort();
      final preferences = await SharedPreferences.getInstance();
      await preferences.setStringList(_credentialReferencesPreferenceKey, next);
      if (!mounted) return;
      setState(() {
        credentialReferences = next;
      });
      _showSnack(strings.credentialSaved);
    } on FormatException catch (error) {
      if (mounted) _showSnack(error.message);
    } catch (_) {
      if (mounted) _showSnack(strings.credentialUnavailable);
    }
  }

  Future<void> deleteCredential(String reference) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          strings.credentialDeleteTitle,
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w400),
        ),
        content: Text(
          strings.credentialDeleteMessage(reference),
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w400),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(strings.credentialCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(strings.credentialDelete),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    try {
      await credentialVault.deleteCredential(reference);
      final next = credentialReferences
          .where((value) => value != reference)
          .toList(growable: false);
      final preferences = await SharedPreferences.getInstance();
      await preferences.setStringList(_credentialReferencesPreferenceKey, next);
      if (!mounted) return;
      setState(() {
        credentialReferences = next;
      });
      _showSnack(strings.credentialDeleted);
    } catch (_) {
      if (mounted) _showSnack(strings.credentialUnavailable);
    }
  }

  Future<void> pickSftpKnownHosts() async {
    try {
      final result = await FilePicker.pickFiles(
        allowMultiple: false,
        withData: true,
        type: FileType.any,
      );
      if (result == null || result.files.isEmpty) return;
      final picked = result.files.single;
      final bytes =
          picked.bytes ??
          (picked.path == null ? null : await File(picked.path!).readAsBytes());
      if (bytes == null || bytes.isEmpty) {
        throw const FormatException('known_hosts 文件为空');
      }
      final content = utf8.decode(bytes).trim();
      final policy = MobileSftpKnownHosts.parse(content);
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(_sftpKnownHostsPreferenceKey, content);
      controller.setSftpKnownHosts(content);
      if (!mounted) return;
      setState(() {
        sftpKnownHosts = content;
      });
      _showSnack('${strings.knownHostsSelected} (${policy.entries.length})');
    } on FormatException {
      if (mounted) _showSnack(strings.knownHostsInvalid);
    } on Object {
      if (mounted) _showSnack(strings.knownHostsSelectionFailed);
    }
  }

  Future<void> clearSftpKnownHosts() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.remove(_sftpKnownHostsPreferenceKey);
    controller.setSftpKnownHosts(null);
    if (!mounted) return;
    setState(() {
      sftpKnownHosts = null;
    });
    _showSnack(strings.knownHostsCleared);
  }

  Future<void> startTask(String id) async {
    await _runTracker.run(
      () => controller.start(
        id,
        concurrency: queueConcurrency,
        maxRetries: retryAttempts,
        speedLimitKbps: speedLimitKbps,
        threadCount: downloadThreadCount,
        onTorrentMetadata: selectTorrentFiles,
      ),
    );
    _scheduleQueue();
  }

  Future<TorrentFileSelection?> selectTorrentFiles(
    DownloadTask task,
    TorrentMetadata metadata,
  ) async {
    if (!metadata.hasMultipleFiles) {
      return TorrentFileSelection(
        selectedIndexes: metadata.files.map((file) => file.index).toList(),
      );
    }
    if (!mounted) return null;
    return showTorrentFileSelectionDialog(
      context,
      strings: strings,
      metadata: metadata,
    );
  }

  Future<void> pauseTask(String id) async {
    await controller.pause(id);
  }

  Future<void> removeTask(String id) async {
    await controller.remove(id);
  }

  Future<void> copyTaskSource(DownloadTask task) async {
    await Clipboard.setData(ClipboardData(text: task.source));
    if (!mounted) return;
    _showSnack(strings.copiedDownloadLink);
  }

  Future<void> openTaskFile(DownloadTask task) async {
    final file = await _existingOutputFile(task);
    if (!mounted) return;
    if (file == null) {
      _showSnack(strings.fileNotFound);
      return;
    }
    final result = await OpenFilex.open(file.path);
    if (!mounted) return;
    if (result.type != ResultType.done) {
      _showSnack(
        result.message.isEmpty ? strings.openFileFailed : result.message,
      );
    }
  }

  Future<void> shareTaskFile(DownloadTask task) async {
    final file = await _existingOutputFile(task);
    if (!mounted) return;
    if (file == null) {
      _showSnack(strings.fileNotFound);
      return;
    }
    try {
      await SharePlus.instance.share(
        ShareParams(files: [XFile(file.path)], text: task.fileName),
      );
    } catch (_) {
      if (!mounted) return;
      _showSnack(strings.shareFileFailed);
    }
  }

  void showTaskProperties(DownloadTask task) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (_) => TaskPropertiesSheet(
        strings: strings,
        task: task,
        filePath: _preferredOutputPath(task),
      ),
    );
  }

  void showTorrentFolder(DownloadTask task) {
    if (!task.hasTorrentFolder) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TorrentFolderPage(
          strings: strings,
          controller: controller,
          task: task,
        ),
      ),
    );
  }

  Future<void> redownloadTask(String id) async {
    await controller.resetForRedownload(id);
    _scheduleQueue();
  }

  Future<File?> _existingOutputFile(DownloadTask task) async {
    for (final fileName in _possibleOutputFileNames(task)) {
      final file = File(p.join(task.outputFolder, fileName));
      if (await file.exists()) {
        return file;
      }
    }
    return null;
  }

  String _preferredOutputPath(DownloadTask task) {
    if (task.isTorrentLike && task.selectedTorrentFiles.length > 1) {
      return p.join(task.outputFolder, task.torrentName ?? task.fileName);
    }
    return p.join(task.outputFolder, _possibleOutputFileNames(task).last);
  }

  List<String> _possibleOutputFileNames(DownloadTask task) {
    if (task.isTorrentLike && task.selectedTorrentFiles.isNotEmpty) {
      return task.selectedTorrentFiles
          .expand((file) => [file.path, file.name])
          .where((name) => name.trim().isNotEmpty)
          .toSet()
          .toList(growable: false);
    }
    final names = <String>[task.fileName];
    final outputName = _taskOutputFileName(task);
    if (outputName != task.fileName) {
      names.add(outputName);
    }
    return names.toList(growable: false);
  }

  void _showSnack(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _confirmExit() async {
    if (_exitDialogShowing || !mounted) return;
    _exitDialogShowing = true;
    try {
      final shouldExit = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(
            strings.exitAppTitle,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w400),
          ),
          content: Text(
            strings.exitAppMessage,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w400),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(strings.stayInApp),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(strings.exitApp),
            ),
          ],
        ),
      );
      if (shouldExit == true && mounted) {
        // 作者: long
        // 根页面确认退出后交给系统关闭应用，未完成任务由控制器的持久化状态负责恢复。
        await SystemNavigator.pop();
      }
    } finally {
      _exitDialogShowing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    // 作者: long
    // 控制器和本地队列是异步恢复的；首帧只显示加载态，避免在 late 字段初始化前读取任务列表导致启动闪退。
    final tasks = loading ? const <DownloadTask>[] : controller.tasks;
    final settingsView = SettingsView(
      strings: strings,
      language: widget.language,
      themeMode: widget.themeMode,
      onThemeModeChanged: setThemeMode,
      queueConcurrency: queueConcurrency,
      downloadThreadCount: downloadThreadCount,
      retryAttempts: retryAttempts,
      speedLimitKbps: speedLimitKbps,
      outputFolderListenable: outputController,
      currentVersion: installedMobileAppVersion,
      updateChecking: updateChecking,
      onLanguageChanged: widget.onLanguageChanged,
      onConcurrencyChanged: setQueueConcurrency,
      onDownloadThreadCountChanged: setDownloadThreadCount,
      onRetryAttemptsChanged: setRetryAttempts,
      onSpeedLimitChanged: setSpeedLimitKbps,
      credentialReferences: credentialReferences,
      onAddCredential: addCredential,
      onDeleteCredential: deleteCredential,
      sftpKnownHostsConfigured: sftpKnownHosts != null,
      onPickSftpKnownHosts: pickSftpKnownHosts,
      onClearSftpKnownHosts: clearSftpKnownHosts,
      onCheckForUpdates: checkForUpdates,
      onPickOutputFolder: pickOutputFolder,
      storageStats: settingsStorageStats,
      storageLoading: settingsStorageLoading,
      storageUnavailable: settingsStorageUnavailable,
    );

    // 作者: long
    // 一级页面没有可返回的上级路由，系统返回和边缘返回都先确认，避免误触退出应用。
    return PopScope<void>(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) unawaited(_confirmExit());
      },
      child: Scaffold(
        extendBody: true,
        body: SafeArea(
          child: loading
              ? Center(
                  child: loadError == null
                      ? const CircularProgressIndicator()
                      : Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(loadError!, textAlign: TextAlign.center),
                              const SizedBox(height: 16),
                              FilledButton.icon(
                                onPressed: _load,
                                icon: const Icon(Icons.refresh),
                                label: const Text('重试'),
                              ),
                            ],
                          ),
                        ),
                )
              : IndexedStack(
                  index: currentTab.index,
                  children: [
                    QueueView(
                      strings: strings,
                      tasks: tasks,
                      filter: queueFilter,
                      onFilterChanged: (value) => setState(() {
                        queueFilter = value;
                      }),
                      onStartTask: startTask,
                      onPauseTask: pauseTask,
                      onRemoveTask: removeTask,
                      onCopySource: copyTaskSource,
                      onShowProperties: showTaskProperties,
                      onOpenTaskDetails: showTorrentFolder,
                      onOpenFile: openTaskFile,
                      onShareFile: shareTaskFile,
                      onRedownloadTask: redownloadTask,
                    ),
                    settingsView,
                  ],
                ),
        ),
        floatingActionButton: loading || currentTab != MobileHomeTab.tasks
            ? null
            : FloatingActionButton(
                key: const ValueKey('new-task-fab'),
                onPressed: showNewTaskDialog,
                tooltip: strings.newTask,
                child: const Icon(Icons.add),
              ),
        bottomNavigationBar: loading
            ? null
            : CompactHomeNavigationBar(
                selectedIndex: currentTab.index,
                onDestinationSelected: (index) {
                  setState(() {
                    currentTab = MobileHomeTab.values[index];
                  });
                },
                destinations: [
                  CompactHomeNavigationDestination(
                    icon: Icons.download_outlined,
                    selectedIcon: Icons.download,
                    label: strings.tabQueue,
                  ),
                  CompactHomeNavigationDestination(
                    icon: Icons.settings_outlined,
                    selectedIcon: Icons.settings,
                    label: strings.tabSettings,
                  ),
                ],
              ),
      ),
    );
  }
}

class CompactHomeNavigationDestination {
  const CompactHomeNavigationDestination({
    required this.icon,
    required this.selectedIcon,
    required this.label,
  });

  final IconData icon;
  final IconData selectedIcon;
  final String label;
}

class CompactHomeNavigationBar extends StatelessWidget {
  const CompactHomeNavigationBar({
    required this.selectedIndex,
    required this.onDestinationSelected,
    required this.destinations,
    super.key,
  });

  final int selectedIndex;
  final ValueChanged<int> onDestinationSelected;
  final List<CompactHomeNavigationDestination> destinations;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final bottomInset = MediaQuery.paddingOf(context).bottom;

    // 作者: long
    // Dock 在安全区内独立布局，不再用负空间或位移塞入系统手势区；放大字体时同步扩高触点。
    final height =
        60.0 +
        (MediaQuery.textScalerOf(context).scale(12) - 12).clamp(0.0, 20.0);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        8,
        16,
        bottomInset > 12 ? bottomInset : 12,
      ),
      child: Center(
        heightFactor: 1,
        child: Container(
          key: const ValueKey('compact-home-navigation-bar'),
          width: destinations.length * 92 + 16,
          height: height,
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            color: colorScheme.surface,
            borderRadius: BorderRadius.circular(40),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.08),
                blurRadius: 24,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Stack(
            children: [
              AnimatedAlign(
                alignment: selectedIndex == 0
                    ? Alignment.centerLeft
                    : Alignment.centerRight,
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 300),
                curve: Curves.easeOutCubic,
                child: FractionallySizedBox(
                  widthFactor: 1 / destinations.length,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(32),
                    ),
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
              Row(
                children: [
                  for (var index = 0; index < destinations.length; index++)
                    Expanded(
                      child: _CompactHomeNavigationItem(
                        destination: destinations[index],
                        selected: selectedIndex == index,
                        colorScheme: colorScheme,
                        onTap: () => onDestinationSelected(index),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CompactHomeNavigationItem extends StatelessWidget {
  const _CompactHomeNavigationItem({
    required this.destination,
    required this.selected,
    required this.colorScheme,
    required this.onTap,
  });

  final CompactHomeNavigationDestination destination;
  final bool selected;
  final ColorScheme colorScheme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final foreground = selected
        ? colorScheme.primary
        : colorScheme.onSurfaceVariant;

    return Semantics(
      button: true,
      selected: selected,
      label: destination.label,
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        key: ValueKey('compact-home-navigation-item-${destination.label}'),
        onTap: onTap,
        splashFactory: NoSplash.splashFactory,
        overlayColor: const WidgetStatePropertyAll(Colors.transparent),
        splashColor: Colors.transparent,
        highlightColor: Colors.transparent,
        borderRadius: BorderRadius.circular(32),
        child: Center(
          child: SizedBox(
            key: ValueKey(
              'compact-home-navigation-indicator-${destination.label}',
            ),
            width: 86,
            child: Center(
              child: Column(
                key: ValueKey(
                  'compact-home-navigation-content-${destination.label}',
                ),
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    selected ? destination.selectedIcon : destination.icon,
                    size: 23,
                    color: foreground,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    destination.label,
                    key: ValueKey(
                      'compact-home-navigation-label-${destination.label}',
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: foreground,
                      fontSize: 11,
                      height: 1.2,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class QueueView extends StatelessWidget {
  const QueueView({
    required this.strings,
    required this.tasks,
    required this.filter,
    required this.onFilterChanged,
    required this.onStartTask,
    required this.onPauseTask,
    required this.onRemoveTask,
    required this.onCopySource,
    required this.onShowProperties,
    required this.onOpenTaskDetails,
    required this.onOpenFile,
    required this.onShareFile,
    required this.onRedownloadTask,
    super.key,
  });

  final AppStrings strings;
  final List<DownloadTask> tasks;
  final QueueFilter filter;
  final ValueChanged<QueueFilter> onFilterChanged;
  final ValueChanged<String> onStartTask;
  final ValueChanged<String> onPauseTask;
  final ValueChanged<String> onRemoveTask;
  final ValueChanged<DownloadTask> onCopySource;
  final ValueChanged<DownloadTask> onShowProperties;
  final ValueChanged<DownloadTask> onOpenTaskDetails;
  final ValueChanged<DownloadTask> onOpenFile;
  final ValueChanged<DownloadTask> onShareFile;
  final ValueChanged<String> onRedownloadTask;

  @override
  Widget build(BuildContext context) {
    final visibleTasks = tasks
        .where((task) => _matchesFilter(task, filter))
        .toList(growable: false);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
          child: Column(
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  strings.tabQueue,
                  key: const ValueKey('queue-page-title'),
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    fontSize: 24,
                    height: 1.25,
                    fontWeight: FontWeight.w400,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              QueueFilterTabs(
                strings: strings,
                tasks: tasks,
                selected: filter,
                onSelected: onFilterChanged,
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: visibleTasks.isEmpty
              ? ListView(
                  padding: const EdgeInsets.fromLTRB(20, 36, 20, 120),
                  children: [EmptyQueueCard(strings: strings)],
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 136),
                  itemCount: visibleTasks.length,
                  itemBuilder: (context, index) {
                    final task = visibleTasks[index];
                    return DownloadTaskCard(
                      strings: strings,
                      task: task,
                      onToggle: () {
                        if (task.canPause) {
                          onPauseTask(task.id);
                        } else if (task.canRun) {
                          onStartTask(task.id);
                        }
                      },
                      onStart: () => onStartTask(task.id),
                      onPause: () => onPauseTask(task.id),
                      onRemove: () => onRemoveTask(task.id),
                      onCopySource: () => onCopySource(task),
                      onShowProperties: () => onShowProperties(task),
                      onOpenDetails: () => onOpenTaskDetails(task),
                      onOpenFile: () => onOpenFile(task),
                      onShareFile: () => onShareFile(task),
                      onRedownload: () => onRedownloadTask(task.id),
                    );
                  },
                ),
        ),
      ],
    );
  }

  bool _matchesFilter(DownloadTask task, QueueFilter filter) {
    return switch (filter) {
      QueueFilter.all => true,
      QueueFilter.unfinished =>
        task.state == DownloadState.running ||
            task.state == DownloadState.queued ||
            task.state == DownloadState.paused,
      QueueFilter.ended =>
        task.state == DownloadState.finished ||
            task.state == DownloadState.handedOff,
      QueueFilter.failed => task.state == DownloadState.failed,
    };
  }
}

class NewTaskDialog extends StatefulWidget {
  const NewTaskDialog({
    required this.strings,
    required this.defaultOutputFolder,
    required this.onPickOutputFolder,
    required this.onReadClipboard,
    required this.onScanQr,
    required this.onLoadStorageStats,
    required this.onInspectTorrentMetadata,
    required this.onCreate,
    this.credentialReferences = const [],
    this.onCreateWithCredential,
    super.key,
  });

  final AppStrings strings;
  final String defaultOutputFolder;
  final Future<String?> Function() onPickOutputFolder;
  final Future<String?> Function() onReadClipboard;
  final Future<String?> Function() onScanQr;
  final Future<StorageStats?> Function(String path) onLoadStorageStats;
  final Future<TorrentMetadata?> Function(String source)
  onInspectTorrentMetadata;
  final Future<bool> Function({
    required String source,
    required String outputFolder,
    String? fileName,
    String? torrentName,
    List<TorrentFileEntry> torrentFiles,
    List<int>? selectedTorrentFileIndexes,
    String? expectedSha256,
    int? hlsVariantIndex,
    bool hlsKeepTransportStream,
  })
  onCreate;
  final List<String> credentialReferences;
  final Future<bool> Function({
    required String source,
    required String outputFolder,
    String? fileName,
    String? torrentName,
    List<TorrentFileEntry> torrentFiles,
    List<int>? selectedTorrentFileIndexes,
    String? expectedSha256,
    String? credentialRef,
    int? hlsVariantIndex,
    bool hlsKeepTransportStream,
  })?
  onCreateWithCredential;

  @override
  State<NewTaskDialog> createState() => _NewTaskDialogState();
}

class _NewTaskDialogState extends State<NewTaskDialog> {
  final sourceController = TextEditingController();
  final fileNameController = TextEditingController();
  final outputFolderController = TextEditingController();
  final sha256Controller = TextEditingController();
  final hlsVariantController = TextEditingController();
  var busy = false;
  var preparingMetadata = false;
  String? errorText;
  var fileNameEdited = false;
  var hlsKeepTransportStream = false;
  String? selectedCredentialReference;
  StorageStats? storageStats;
  var storageLoading = false;
  var storageUnavailable = false;
  var storageRequestId = 0;

  AppStrings get strings => widget.strings;

  @override
  void initState() {
    super.initState();
    outputFolderController.text = widget.defaultOutputFolder;
    unawaited(refreshStorageStats());
  }

  @override
  void dispose() {
    sourceController.dispose();
    fileNameController.dispose();
    outputFolderController.dispose();
    sha256Controller.dispose();
    hlsVariantController.dispose();
    super.dispose();
  }

  Future<void> createFromInput() async {
    await createFromSource(sourceController.text);
  }

  Future<void> pickOutputFolder() async {
    final selected = await widget.onPickOutputFolder();
    if (!mounted || selected == null || selected.trim().isEmpty) return;
    setState(() {
      outputFolderController.text = selected.trim();
    });
    await refreshStorageStats();
  }

  Future<void> pasteSource() async {
    final source = await widget.onReadClipboard();
    if (!mounted) return;
    if (source == null || source.trim().isEmpty) {
      setState(() => errorText = strings.clipboardEmpty);
      return;
    }
    setSource(source);
  }

  Future<void> scanSource() async {
    final source = await widget.onScanQr();
    if (!mounted || source == null || source.trim().isEmpty) return;
    setSource(source);
  }

  void setSource(String source) {
    final normalized = source.trim();
    sourceController.value = TextEditingValue(
      text: normalized,
      selection: TextSelection.collapsed(offset: normalized.length),
    );
    syncSuggestedFileName(normalized);
    setState(() => errorText = null);
  }

  Future<void> refreshStorageStats() async {
    final requestId = ++storageRequestId;
    final path = outputFolderController.text.trim();
    if (mounted) {
      setState(() {
        storageLoading = true;
        storageUnavailable = false;
      });
    }
    final stats = path.isEmpty ? null : await widget.onLoadStorageStats(path);
    if (!mounted || requestId != storageRequestId) return;
    setState(() {
      storageStats = stats;
      storageLoading = false;
      storageUnavailable = stats == null;
    });
  }

  Future<void> createFromSource(String source) async {
    final normalized = source.trim();
    if (normalized.isEmpty) {
      setState(() {
        errorText = strings.sourceRequired;
      });
      return;
    }
    if (normalized.length > _maxDownloadSourceLength) {
      setState(() {
        errorText = strings.sourceTooLong;
      });
      return;
    }
    final expectedSha256 = normalizeSha256Text(sha256Controller.text);
    if (expectedSha256 != null && !isValidSha256(expectedSha256)) {
      setState(() {
        errorText = strings.sha256Invalid;
      });
      return;
    }
    final protocol = detectProtocol(normalized);
    if (protocol == 'unknown') {
      setState(() {
        errorText = strings.sourceUnsupported;
      });
      return;
    }
    if (selectedCredentialReference != null &&
        !supportsMobileCredentialProtocol(protocol)) {
      setState(() {
        busy = false;
        errorText = strings.credentialUnsupportedProtocol;
      });
      return;
    }
    int? hlsVariantIndex;
    if (protocol == 'm3u8' && hlsVariantController.text.trim().isNotEmpty) {
      hlsVariantIndex = int.tryParse(hlsVariantController.text.trim());
      if (hlsVariantIndex == null || hlsVariantIndex < 0) {
        setState(() {
          errorText = strings.hlsVariantInvalid;
        });
        return;
      }
    }
    setState(() {
      busy = true;
      preparingMetadata = protocol == 'torrent' || protocol == 'magnet';
      errorText = null;
    });
    var effectiveFileName = fileNameController.text;
    String? torrentName;
    var torrentFiles = const <TorrentFileEntry>[];
    List<int>? selectedTorrentFileIndexes;
    if (protocol == 'torrent' || protocol == 'magnet') {
      try {
        // 作者: long
        // Torrent/Magnet 的文件选择是新建参数，必须在写入队列前完成，取消时不会留下暂停的半成品任务。
        final metadata = await widget.onInspectTorrentMetadata(normalized);
        if (!mounted) return;
        if (metadata == null) {
          setState(() {
            busy = false;
            errorText = strings.torrentMetadataFailed;
          });
          return;
        }

        final selection = await selectTorrentFilesForMetadata(metadata);
        if (!mounted) return;
        if (selection == null) {
          setState(() {
            busy = false;
          });
          return;
        }
        if (selection.selectedIndexes.isEmpty) {
          setState(() {
            busy = false;
            errorText = strings.torrentSelectionRequired;
          });
          return;
        }

        torrentName = metadata.name;
        torrentFiles = metadata.files;
        selectedTorrentFileIndexes = selection.selectedIndexes;
        effectiveFileName = torrentDisplayName(
          metadata,
          selectedIndexes: selectedTorrentFileIndexes,
        );
      } catch (_) {
        if (!mounted) return;
        setState(() {
          busy = false;
          errorText = strings.torrentMetadataFailed;
        });
        return;
      }
    }
    // 作者: long。准备阶段可退出且迟到结果不入队；真正提交队列时暂时锁定关闭，避免用户误以为已取消。
    setState(() => preparingMetadata = false);
    try {
      final created = widget.onCreateWithCredential == null
          ? await widget.onCreate(
              source: normalized,
              outputFolder: outputFolderController.text,
              fileName: effectiveFileName,
              torrentName: torrentName,
              torrentFiles: torrentFiles,
              selectedTorrentFileIndexes: selectedTorrentFileIndexes,
              expectedSha256: expectedSha256,
              hlsVariantIndex: hlsVariantIndex,
              hlsKeepTransportStream: hlsKeepTransportStream,
            )
          : await widget.onCreateWithCredential!(
              source: normalized,
              outputFolder: outputFolderController.text,
              fileName: effectiveFileName,
              torrentName: torrentName,
              torrentFiles: torrentFiles,
              selectedTorrentFileIndexes: selectedTorrentFileIndexes,
              expectedSha256: expectedSha256,
              credentialRef: selectedCredentialReference,
              hlsVariantIndex: hlsVariantIndex,
              hlsKeepTransportStream: hlsKeepTransportStream,
            );
      if (!mounted) return;
      if (created) {
        Navigator.of(context).pop();
        return;
      }
    } catch (_) {
      // 作者: long。凭据或磁盘异常只留在当前弹框，释放操作锁后允许修改、重试或关闭，不泄露底层凭据错误。
      if (mounted) setState(() => errorText = '无法保存下载任务，请检查存储空间和凭据后重试。');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<TorrentFileSelection?> selectTorrentFilesForMetadata(
    TorrentMetadata metadata,
  ) {
    if (!metadata.hasMultipleFiles) {
      return Future.value(
        TorrentFileSelection(
          selectedIndexes: metadata.files.map((file) => file.index).toList(),
        ),
      );
    }
    return showTorrentFileSelectionDialog(
      context,
      strings: strings,
      metadata: metadata,
    );
  }

  void syncSuggestedFileName(String source) {
    if (fileNameEdited) return;
    final normalized = source.trim();
    fileNameController.text = normalized.isEmpty
        ? ''
        : suggestedFileName(normalized);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final chinese = strings.language == AppLanguage.zh;
    Widget field(
      TextEditingController controller,
      String label,
      String key, {
      int lines = 1,
      Widget? suffix,
      ValueChanged<String>? onChanged,
    }) => TextField(
      key: ValueKey(key),
      controller: controller,
      enabled: !busy,
      minLines: lines,
      maxLines: lines == 1 ? 3 : lines,
      style: const TextStyle(fontSize: 14, height: 1.4),
      decoration: InputDecoration(
        labelText: label,
        suffixIcon: suffix,
        alignLabelWithHint: true,
      ),
      onChanged: onChanged,
    );
    return PopScope(
      canPop: !busy || preparingMetadata,
      child: Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
        alignment: MediaQuery.sizeOf(context).width < 600
            ? Alignment.bottomCenter
            : Alignment.center,
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 500,
            maxHeight: MediaQuery.sizeOf(context).height * 0.88,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        strings.newDownload,
                        style: const TextStyle(fontSize: 18),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('new-task-paste'),
                      tooltip: strings.createFromClipboard,
                      onPressed: busy ? null : pasteSource,
                      icon: const Icon(Icons.content_paste_outlined),
                    ),
                    IconButton(
                      key: const ValueKey('new-task-scan'),
                      tooltip: strings.scanQr,
                      onPressed: busy ? null : scanSource,
                      icon: const Icon(Icons.qr_code_scanner),
                    ),
                    IconButton(
                      key: const ValueKey('new-task-close'),
                      tooltip: strings.close,
                      onPressed: busy && !preparingMetadata
                          ? null
                          : () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        key: const ValueKey('new-task-source'),
                        controller: sourceController,
                        minLines: 5,
                        maxLines: 5,
                        enabled: !busy,
                        keyboardType: TextInputType.multiline,
                        style: const TextStyle(fontSize: 14, height: 1.4),
                        decoration: InputDecoration(
                          labelText: strings.sourceLink,
                          alignLabelWithHint: true,
                          errorText: errorText,
                          errorMaxLines: 5,
                        ),
                        onChanged: (value) {
                          syncSuggestedFileName(value);
                          if (errorText != null) {
                            setState(() => errorText = null);
                          }
                        },
                      ),
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: sourceController,
                        builder: (context, value, _) {
                          final protocol = detectProtocol(value.text.trim());
                          if (protocol == 'unknown') {
                            return const SizedBox(height: 16);
                          }
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.link,
                                  color: colors.primary,
                                  size: 16,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  protocolLabel(protocol),
                                  style: TextStyle(
                                    color: colors.primary,
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                      field(
                        fileNameController,
                        strings.fileName,
                        'new-task-file-name',
                        onChanged: (_) => fileNameEdited = true,
                      ),
                      const SizedBox(height: 16),
                      field(
                        outputFolderController,
                        strings.outputFolder,
                        'new-task-output-folder',
                        suffix: IconButton(
                          key: const ValueKey('new-task-pick-folder'),
                          tooltip: strings.chooseFolder,
                          onPressed: busy ? null : pickOutputFolder,
                          icon: const Icon(Icons.folder_open_outlined),
                        ),
                        onChanged: (_) => unawaited(refreshStorageStats()),
                      ),
                      const SizedBox(height: 12),
                      StorageStatsPanel(
                        key: const ValueKey('new-task-storage-stats'),
                        strings: strings,
                        stats: storageStats,
                        loading: storageLoading,
                        unavailable: storageUnavailable,
                      ),
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: sourceController,
                        builder: (context, value, _) {
                          if (detectProtocol(value.text.trim()) != 'm3u8') {
                            return const SizedBox.shrink();
                          }
                          return Padding(
                            padding: const EdgeInsets.only(top: 16),
                            child: Column(
                              children: [
                                TextField(
                                  key: const ValueKey('new-task-hls-variant'),
                                  controller: hlsVariantController,
                                  enabled: !busy,
                                  keyboardType: TextInputType.number,
                                  decoration: InputDecoration(
                                    labelText: strings.hlsVariantSetting,
                                    helperText: strings.hlsVariantHint,
                                  ),
                                ),
                                SwitchListTile.adaptive(
                                  key: const ValueKey('new-task-hls-keep-ts'),
                                  contentPadding: EdgeInsets.zero,
                                  title: Text(
                                    strings.hlsKeepTsSetting,
                                    style: const TextStyle(fontSize: 14),
                                  ),
                                  value: hlsKeepTransportStream,
                                  onChanged: busy
                                      ? null
                                      : (value) => setState(
                                          () => hlsKeepTransportStream = value,
                                        ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                      const SizedBox(height: 8),
                      ExpansionTile(
                        key: const ValueKey('new-task-advanced'),
                        tilePadding: EdgeInsets.zero,
                        shape: const Border(),
                        collapsedShape: const Border(),
                        title: Text(
                          chinese ? '更多选项' : 'More options',
                          style: const TextStyle(fontSize: 14),
                        ),
                        children: [
                          if (widget.credentialReferences.isNotEmpty) ...[
                            DropdownButtonFormField<String>(
                              key: const ValueKey(
                                'new-task-credential-reference',
                              ),
                              initialValue: selectedCredentialReference ?? '',
                              isExpanded: true,
                              decoration: InputDecoration(
                                labelText: strings.credentialReference,
                              ),
                              items: [
                                DropdownMenuItem(
                                  value: '',
                                  child: Text(strings.credentialNone),
                                ),
                                ...widget.credentialReferences.map(
                                  (reference) => DropdownMenuItem(
                                    value: reference,
                                    child: Text(reference),
                                  ),
                                ),
                              ],
                              onChanged: busy
                                  ? null
                                  : (value) => setState(
                                      () => selectedCredentialReference =
                                          value == null || value.isEmpty
                                          ? null
                                          : value,
                                    ),
                            ),
                            const SizedBox(height: 16),
                          ],
                          field(
                            sha256Controller,
                            chinese ? 'SHA-256（可选）' : 'SHA-256 (optional)',
                            'new-task-sha256',
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
                // 作者: long。提交保持在面板底部，元数据等待与字段错误不关闭表单、不丢失用户输入。
                child: FilledButton.icon(
                  key: const ValueKey('new-task-submit'),
                  onPressed: busy ? null : createFromInput,
                  icon: busy
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.download_outlined, size: 20),
                  label: Text(
                    busy
                        ? (chinese ? '正在准备资源…' : 'Preparing resource…')
                        : strings.startDownload,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Future<TorrentFileSelection?> showTorrentFileSelectionDialog(
  BuildContext context, {
  required AppStrings strings,
  required TorrentMetadata metadata,
}) {
  return showDialog<TorrentFileSelection>(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        TorrentFileSelectionDialog(strings: strings, metadata: metadata),
  );
}

class TorrentFileSelectionDialog extends StatefulWidget {
  const TorrentFileSelectionDialog({
    required this.strings,
    required this.metadata,
    super.key,
  });

  final AppStrings strings;
  final TorrentMetadata metadata;

  @override
  State<TorrentFileSelectionDialog> createState() =>
      _TorrentFileSelectionDialogState();
}

class _TorrentFileSelectionDialogState
    extends State<TorrentFileSelectionDialog> {
  late final Set<int> selectedIndexes;

  AppStrings get strings => widget.strings;

  @override
  void initState() {
    super.initState();
    selectedIndexes = widget.metadata.files.map((file) => file.index).toSet();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final files = widget.metadata.files;

    return MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: MediaQuery.textScalerOf(context)),
      child: Dialog(
        key: const ValueKey('torrent-file-selection-dialog'),
        insetPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        clipBehavior: Clip.antiAlias,
        child: LayoutBuilder(
          builder: (context, constraints) {
            // 作者: long
            // 种子和磁力链接的内容确认需要对比大量文件，弹框占满安全区内的可用空间，仅保留必要边距。
            return SizedBox(
              width: constraints.maxWidth,
              height: constraints.maxHeight,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            strings.selectTorrentFiles,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.titleMedium?.copyWith(
                              fontSize: 16,
                              fontWeight: FontWeight.w400,
                            ),
                          ),
                        ),
                        Text(
                          strings.torrentSelectedCount(selectedIndexes.length),
                          style: textTheme.labelSmall?.copyWith(
                            color: colorScheme.primary,
                            fontWeight: FontWeight.w400,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      strings.selectTorrentFilesHint,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        TextButton.icon(
                          onPressed: () {
                            setState(() {
                              selectedIndexes
                                ..clear()
                                ..addAll(files.map((file) => file.index));
                            });
                          },
                          icon: const Icon(Icons.done_all, size: 16),
                          label: Text(strings.selectAll),
                        ),
                        const SizedBox(width: 4),
                        TextButton.icon(
                          onPressed: () {
                            setState(selectedIndexes.clear);
                          },
                          icon: const Icon(Icons.remove_done, size: 16),
                          label: Text(strings.selectNone),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Expanded(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          border: Border.all(color: colorScheme.outlineVariant),
                          borderRadius: BorderRadius.circular(24),
                        ),
                        child: ListView.separated(
                          key: const ValueKey('torrent-file-list'),
                          itemCount: files.length,
                          separatorBuilder: (context, index) => Divider(
                            height: 1,
                            thickness: 1,
                            color: colorScheme.outlineVariant,
                          ),
                          itemBuilder: (context, index) {
                            final file = files[index];
                            final selected = selectedIndexes.contains(
                              file.index,
                            );
                            final format = _torrentFileFormat(file.path);
                            return Material(
                              color: selected
                                  ? colorScheme.primaryContainer.withValues(
                                      alpha: 0.24,
                                    )
                                  : Colors.transparent,
                              child: InkWell(
                                key: ValueKey('torrent-file-${file.index}'),
                                onTap: () =>
                                    _setFileSelected(file.index, !selected),
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    4,
                                    8,
                                    10,
                                    8,
                                  ),
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Checkbox(
                                        value: selected,
                                        onChanged: (value) => _setFileSelected(
                                          file.index,
                                          value == true,
                                        ),
                                        visualDensity: VisualDensity.compact,
                                      ),
                                      const SizedBox(width: 2),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              file.name,
                                              key: ValueKey(
                                                'torrent-file-name-${file.index}',
                                              ),
                                              softWrap: true,
                                              overflow: TextOverflow.visible,
                                              style: const TextStyle(
                                                fontSize: 16,
                                                height: 1.28,
                                                fontWeight: FontWeight.w400,
                                              ),
                                            ),
                                            if (file.path != file.name) ...[
                                              const SizedBox(height: 3),
                                              Text(
                                                file.path,
                                                key: ValueKey(
                                                  'torrent-file-path-${file.index}',
                                                ),
                                                softWrap: true,
                                                overflow: TextOverflow.visible,
                                                style: TextStyle(
                                                  fontSize: 13,
                                                  height: 1.25,
                                                  color: colorScheme
                                                      .onSurfaceVariant,
                                                  fontWeight: FontWeight.w400,
                                                ),
                                              ),
                                            ],
                                            const SizedBox(height: 5),
                                            Wrap(
                                              spacing: 12,
                                              runSpacing: 3,
                                              children: [
                                                Text(
                                                  '${strings.fileFormat}: ${format ?? strings.unknownFileFormat}',
                                                  key: ValueKey(
                                                    'torrent-file-format-${file.index}',
                                                  ),
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    color: colorScheme
                                                        .onSurfaceVariant,
                                                    fontWeight: FontWeight.w400,
                                                  ),
                                                ),
                                                Text(
                                                  '${strings.fileSize}: ${formatBytes(file.size)}',
                                                  key: ValueKey(
                                                    'torrent-file-size-${file.index}',
                                                  ),
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    color: colorScheme
                                                        .onSurfaceVariant,
                                                    fontWeight: FontWeight.w400,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: TextButton(
                            onPressed: () => Navigator.of(context).pop(),
                            child: Text(strings.close),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: FilledButton.icon(
                            key: const ValueKey(
                              'torrent-file-selection-confirm',
                            ),
                            onPressed: selectedIndexes.isEmpty
                                ? null
                                : () => Navigator.of(context).pop(
                                    TorrentFileSelection(
                                      selectedIndexes: selectedIndexes.toList(
                                        growable: false,
                                      )..sort(),
                                    ),
                                  ),
                            icon: const Icon(Icons.check, size: 17),
                            label: Text(strings.confirmSelection),
                            style: FilledButton.styleFrom(
                              textStyle: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w400,
                              ),
                              minimumSize: const Size.fromHeight(42),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(24),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  void _setFileSelected(int index, bool selected) {
    setState(() {
      if (selected) {
        selectedIndexes.add(index);
      } else {
        selectedIndexes.remove(index);
      }
    });
  }
}

String? _torrentFileFormat(String filePath) {
  final extension = p.extension(filePath).replaceFirst('.', '').trim();
  if (extension.isEmpty) return null;
  return extension.toUpperCase();
}

class StorageStatsPanel extends StatelessWidget {
  const StorageStatsPanel({
    required this.strings,
    required this.stats,
    required this.loading,
    required this.unavailable,
    super.key,
  });

  final AppStrings strings;
  final StorageStats? stats;
  final bool loading;
  final bool unavailable;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      constraints: const BoxConstraints(minHeight: 62),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
      ),
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 180),
        child: loading && stats == null
            ? _StorageMessage(
                key: const ValueKey('loading-storage'),
                icon: Icons.storage_outlined,
                label: strings.storageLoading,
              )
            : stats == null || unavailable
            ? _StorageMessage(
                key: const ValueKey('storage-unavailable'),
                icon: Icons.error_outline,
                label: strings.storageUnavailable,
              )
            : Row(
                key: const ValueKey('storage-stats'),
                children: [
                  Expanded(
                    child: StorageStatItem(
                      label: strings.storageTotal,
                      value: formatBytes(stats!.totalBytes),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: StorageStatItem(
                      label: strings.storageUsed,
                      value: formatBytes(stats!.usedBytes),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: StorageStatItem(
                      label: strings.storageFree,
                      value: formatBytes(stats!.freeBytes),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

class _StorageMessage extends StatelessWidget {
  const _StorageMessage({required this.icon, required this.label, super.key});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Row(
      children: [
        Icon(icon, size: 16, color: colorScheme.onSurfaceVariant),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            label,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: colorScheme.onSurfaceVariant,
              fontSize: 11.5,
              fontWeight: FontWeight.w400,
            ),
          ),
        ),
      ],
    );
  }
}

class StorageStatItem extends StatelessWidget {
  const StorageStatItem({required this.label, required this.value, super.key});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      constraints: const BoxConstraints(minHeight: 46),
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
      decoration: BoxDecoration(
        color: colorScheme.surface,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: colorScheme.onSurfaceVariant,
              fontSize: 11,
              fontWeight: FontWeight.w400,
            ),
          ),
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              maxLines: 1,
              style: TextStyle(
                color: colorScheme.onSurface,
                fontSize: 12,
                fontWeight: FontWeight.w400,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class QrScannerPage extends StatefulWidget {
  const QrScannerPage({required this.strings, super.key});

  final AppStrings strings;

  @override
  State<QrScannerPage> createState() => _QrScannerPageState();
}

class _QrScannerPageState extends State<QrScannerPage> {
  final controller = MobileScannerController(
    detectionSpeed: DetectionSpeed.normal,
  );
  var handled = false;

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void handleBarcode(BarcodeCapture capture) {
    if (handled) return;
    final value = capture.barcodes
        .map((barcode) => barcode.rawValue ?? barcode.displayValue)
        .whereType<String>()
        .map((text) => text.trim())
        .where((text) => text.isNotEmpty)
        .firstOrNull;
    if (value == null) return;
    handled = true;
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text(widget.strings.scanQrTitle),
        foregroundColor: Colors.white,
        backgroundColor: Colors.black,
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(widget.strings.close),
          ),
        ],
      ),
      body: Stack(
        children: [
          MobileScanner(
            controller: controller,
            onDetect: handleBarcode,
            // 作者: long
            // 相机权限或设备不可用时直接展示原因，避免扫描页只剩黑屏让用户误以为正在识别。
            errorBuilder: (context, error) => Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  widget.strings.scannerUnavailable,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w400,
                  ),
                ),
              ),
            ),
          ),
          Center(
            child: Container(
              width: 260,
              height: 260,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.white, width: 2),
              ),
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 28),
              color: Colors.black.withValues(alpha: 0.58),
              child: Text(
                widget.strings.scanQrPrompt,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w400,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class QueueFilterTabs extends StatelessWidget {
  const QueueFilterTabs({
    required this.strings,
    required this.tasks,
    required this.selected,
    required this.onSelected,
    super.key,
  });

  final AppStrings strings;
  final List<DownloadTask> tasks;
  final QueueFilter selected;
  final ValueChanged<QueueFilter> onSelected;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final counts = <QueueFilter, int>{
      QueueFilter.all: tasks.length,
      QueueFilter.unfinished: _countAny(const {
        DownloadState.running,
        DownloadState.queued,
        DownloadState.paused,
      }),
      QueueFilter.ended: _countAny(const {
        DownloadState.finished,
        DownloadState.handedOff,
      }),
      QueueFilter.failed: _count(DownloadState.failed),
    };

    return Container(
      height: 42,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Row(
        children: [
          for (final filter in QueueFilter.values)
            Expanded(
              child: Padding(
                padding: EdgeInsets.only(left: filter.index == 0 ? 0 : 2),
                child: QueueFilterTabButton(
                  label: _label(filter),
                  count: counts[filter] ?? 0,
                  selected: filter == selected,
                  onTap: () => onSelected(filter),
                ),
              ),
            ),
        ],
      ),
    );
  }

  int _count(DownloadState state) {
    return tasks.where((task) => task.state == state).length;
  }

  int _countAny(Set<DownloadState> states) {
    return tasks.where((task) => states.contains(task.state)).length;
  }

  String _label(QueueFilter filter) {
    return switch (filter) {
      QueueFilter.all => strings.queueAll,
      QueueFilter.unfinished => strings.queueUnfinished,
      QueueFilter.ended => strings.queueEnded,
      QueueFilter.failed => strings.queueFailed,
    };
  }
}

class QueueFilterTabButton extends StatelessWidget {
  const QueueFilterTabButton({
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
    super.key,
  });

  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foreground = selected
        ? colorScheme.primary
        : colorScheme.onSurfaceVariant;

    return Semantics(
      button: true,
      selected: selected,
      label: '$label($count)',
      onTap: onTap,
      child: ExcludeSemantics(
        child: Material(
          color: selected ? colorScheme.surface : Colors.transparent,
          borderRadius: BorderRadius.circular(20),
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(20),
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  '$label($count)',
                  maxLines: 1,
                  style: TextStyle(
                    color: foreground,
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w400 : FontWeight.w400,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    required this.strings,
    required this.settings,
    super.key,
  });

  final AppStrings strings;
  final SettingsView settings;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 44,
        title: Text(
          strings.settings,
          style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w400),
        ),
      ),
      body: SafeArea(
        child: MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: MediaQuery.textScalerOf(context)),
          child: settings,
        ),
      ),
    );
  }
}

class SettingsView extends StatelessWidget {
  const SettingsView({
    required this.strings,
    required this.language,
    this.themeMode = ThemeMode.system,
    this.onThemeModeChanged,
    required this.queueConcurrency,
    required this.downloadThreadCount,
    required this.retryAttempts,
    required this.speedLimitKbps,
    required this.outputFolderListenable,
    this.currentVersion = mobileAppVersion,
    this.updateChecking = false,
    required this.onLanguageChanged,
    required this.onConcurrencyChanged,
    required this.onDownloadThreadCountChanged,
    required this.onRetryAttemptsChanged,
    required this.onSpeedLimitChanged,
    this.credentialReferences = const [],
    this.onAddCredential,
    this.onDeleteCredential,
    this.sftpKnownHostsConfigured = false,
    this.onPickSftpKnownHosts,
    this.onClearSftpKnownHosts,
    this.onCheckForUpdates,
    required this.onPickOutputFolder,
    required this.storageStats,
    required this.storageLoading,
    required this.storageUnavailable,
    super.key,
  });

  final AppStrings strings;
  final AppLanguage language;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode>? onThemeModeChanged;
  final int queueConcurrency;
  final int downloadThreadCount;
  final int retryAttempts;
  final int speedLimitKbps;
  final ValueListenable<TextEditingValue> outputFolderListenable;
  final String currentVersion;
  final bool updateChecking;
  final ValueChanged<AppLanguage> onLanguageChanged;
  final ValueChanged<int> onConcurrencyChanged;
  final ValueChanged<int> onDownloadThreadCountChanged;
  final ValueChanged<int> onRetryAttemptsChanged;
  final ValueChanged<int> onSpeedLimitChanged;
  final List<String> credentialReferences;
  final VoidCallback? onAddCredential;
  final ValueChanged<String>? onDeleteCredential;
  final bool sftpKnownHostsConfigured;
  final VoidCallback? onPickSftpKnownHosts;
  final VoidCallback? onClearSftpKnownHosts;
  final VoidCallback? onCheckForUpdates;
  final VoidCallback onPickOutputFolder;
  final StorageStats? storageStats;
  final bool storageLoading;
  final bool storageUnavailable;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;

    // 作者: long。标题属于固定页面导航，只有设置项滚动，避免长列表滑动后丢失页面标识。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            strings.settings,
            key: const ValueKey('settings-page-title'),
            style: textTheme.titleLarge?.copyWith(
              fontSize: 24,
              height: 1.25,
              fontWeight: FontWeight.w400,
            ),
          ),
        ),
        Expanded(
          child: ListView(
            key: const ValueKey('settings-content-scroll'),
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 136),
            children: [
              _SettingsGroupLabel(title: strings.appearance),
              SettingsGroupCard(
                children: [
                  PopupMenuButton<ThemeMode>(
                    key: const ValueKey('settings-theme-mode'),
                    tooltip: strings.themeSetting,
                    initialValue: themeMode,
                    enabled: onThemeModeChanged != null,
                    onSelected: onThemeModeChanged,
                    position: PopupMenuPosition.under,
                    itemBuilder: (context) => [
                      for (final mode in [
                        ThemeMode.dark,
                        ThemeMode.light,
                        ThemeMode.system,
                      ])
                        CheckedPopupMenuItem<ThemeMode>(
                          key: ValueKey('settings-theme-${mode.name}'),
                          value: mode,
                          checked: themeMode == mode,
                          child: Text(strings.themeModeLabel(mode)),
                        ),
                    ],
                    child: SettingsCompactRow(
                      icon: Icons.brightness_6_outlined,
                      title: strings.themeSetting,
                      subtitle: strings.themeModeLabel(themeMode),
                      trailing: const Icon(Icons.expand_more, size: 20),
                    ),
                  ),
                ],
              ),
              _SettingsGroupLabel(
                title: language == AppLanguage.zh ? '存储' : 'Storage',
              ),
              SettingsGroupCard(
                children: [
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: outputFolderListenable,
                    builder: (context, value, _) {
                      return SettingsCompactRow(
                        icon: Icons.folder_outlined,
                        title: strings.outputFolder,
                        subtitle: value.text,
                        trailing: IconButton(
                          tooltip: strings.chooseFolder,
                          onPressed: onPickOutputFolder,
                          icon: const Icon(
                            Icons.drive_folder_upload_outlined,
                            size: 20,
                          ),
                          constraints: const BoxConstraints.tightFor(
                            width: 44,
                            height: 44,
                          ),
                          padding: EdgeInsets.zero,
                        ),
                      );
                    },
                  ),
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: outputFolderListenable,
                    builder: (context, value, _) => StorageStatsPanel(
                      key: const ValueKey('settings-storage-stats'),
                      strings: strings,
                      stats: storageStats,
                      loading: storageLoading,
                      unavailable: storageUnavailable,
                    ),
                  ),
                ],
              ),
              _SettingsGroupLabel(
                title: language == AppLanguage.zh ? '下载' : 'Downloads',
              ),
              SettingsGroupCard(
                children: [
                  SettingsNumberInput(
                    key: const ValueKey('settings-concurrency'),
                    icon: Icons.download_outlined,
                    title: strings.concurrencySetting,
                    subtitle: strings.concurrencySettingHint,
                    valueText: '$queueConcurrency',
                    hintText: '$defaultQueueConcurrency',
                    suffixText: language == AppLanguage.zh ? '个' : '',
                    onSubmitted: (value) {
                      final parsed = parseBoundedInteger(
                        value,
                        min: 1,
                        max: maxQueueConcurrency,
                      );
                      if (parsed != null) onConcurrencyChanged(parsed);
                    },
                  ),
                  SettingsNumberInput(
                    key: const ValueKey('settings-thread-count'),
                    icon: Icons.settings_outlined,
                    title: strings.downloadThreadsSetting,
                    subtitle: strings.downloadThreadsHint,
                    valueText: '$downloadThreadCount',
                    hintText: '$defaultDownloadThreadCount',
                    suffixText: language == AppLanguage.zh ? '线程' : '',
                    onSubmitted: (value) {
                      final parsed = parseBoundedInteger(
                        value,
                        min: 1,
                        max: maxDownloadThreadCount,
                      );
                      if (parsed != null) onDownloadThreadCountChanged(parsed);
                    },
                  ),
                  SettingsNumberInput(
                    key: const ValueKey('settings-retry-attempts'),
                    icon: Icons.restart_alt,
                    title: strings.retryAttemptsSetting,
                    subtitle: strings.retryAttemptsHint,
                    valueText: '$retryAttempts',
                    hintText: '$defaultRetryAttempts',
                    suffixText: language == AppLanguage.zh ? '次' : '',
                    onSubmitted: (value) {
                      final parsed = parseBoundedInteger(
                        value,
                        min: 0,
                        max: maxRetryAttempts,
                      );
                      if (parsed != null) onRetryAttemptsChanged(parsed);
                    },
                  ),
                  SettingsNumberInput(
                    key: const ValueKey('settings-speed-limit'),
                    icon: Icons.speed_outlined,
                    title: strings.speedLimitSetting,
                    subtitle: strings.speedLimitHint,
                    valueText: speedLimitInputValue(speedLimitKbps),
                    hintText: language == AppLanguage.zh ? '不限速' : 'Unlimited',
                    suffixText: 'MB/s',
                    allowDecimal: true,
                    allowEmpty: true,
                    onSubmitted: (value) {
                      final parsed = parseSpeedLimitInputKbps(value);
                      if (parsed != null) onSpeedLimitChanged(parsed);
                    },
                  ),
                ],
              ),
              _SettingsGroupLabel(
                title: language == AppLanguage.zh ? '安全与应用' : 'Security & app',
              ),
              SettingsGroupCard(
                children: [
                  if (onAddCredential != null)
                    MobileCredentialSettingsSection(
                      strings: strings,
                      references: credentialReferences,
                      onAdd: onAddCredential!,
                      onDelete: onDeleteCredential,
                    ),
                  if (onPickSftpKnownHosts != null)
                    MobileSftpHostKeySettingsSection(
                      strings: strings,
                      configured: sftpKnownHostsConfigured,
                      onPick: onPickSftpKnownHosts!,
                      onClear: onClearSftpKnownHosts,
                    ),
                  SettingsCompactRow(
                    icon: Icons.info_outline,
                    title: strings.currentVersion,
                    subtitle: 'v$currentVersion',
                    trailing: updateChecking
                        ? const SizedBox(
                            width: 44,
                            height: 44,
                            child: Center(
                              child: SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                            ),
                          )
                        : IconButton(
                            key: const ValueKey('settings-check-updates'),
                            tooltip: strings.checkForUpdates,
                            onPressed: onCheckForUpdates,
                            icon: const Icon(Icons.system_update_alt, size: 16),
                            constraints: const BoxConstraints.tightFor(
                              width: 44,
                              height: 44,
                            ),
                            padding: EdgeInsets.zero,
                          ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class MobileCredentialDraft {
  const MobileCredentialDraft({
    required this.reference,
    required this.username,
    required this.password,
    this.privateKeyPem,
    this.passphrase,
  });

  final String reference;
  final String username;
  final String password;
  final String? privateKeyPem;
  final String? passphrase;
}

class MobileCredentialSettingsSection extends StatelessWidget {
  const MobileCredentialSettingsSection({
    required this.strings,
    required this.references,
    required this.onAdd,
    this.onDelete,
    super.key,
  });

  final AppStrings strings;
  final List<String> references;
  final VoidCallback onAdd;
  final ValueChanged<String>? onDelete;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsCompactRow(
          icon: Icons.key_outlined,
          title: strings.credentialSettings,
          subtitle: strings.credentialSettingsHint,
          trailing: IconButton(
            key: const ValueKey('settings-add-credential'),
            tooltip: strings.addCredential,
            onPressed: onAdd,
            icon: const Icon(Icons.add, size: 17),
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
            padding: EdgeInsets.zero,
          ),
        ),
        if (references.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(32, 2, 4, 4),
            child: Text(
              strings.noCredentials,
              style: textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontSize: 11,
                height: 1.15,
                fontWeight: FontWeight.w400,
              ),
            ),
          )
        else
          for (final reference in references)
            Padding(
              padding: const EdgeInsets.only(left: 32, top: 1, bottom: 1),
              child: Row(
                children: [
                  Icon(
                    Icons.lock_outline,
                    size: 14,
                    color: colorScheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      reference,
                      key: ValueKey('settings-credential-$reference'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurface,
                        fontSize: 11,
                        height: 1.1,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                  ),
                  IconButton(
                    key: ValueKey('settings-delete-credential-$reference'),
                    tooltip: strings.credentialDelete,
                    onPressed: onDelete == null
                        ? null
                        : () => onDelete!(reference),
                    icon: const Icon(Icons.delete_outline, size: 15),
                    constraints: const BoxConstraints.tightFor(
                      width: 32,
                      height: 32,
                    ),
                    padding: EdgeInsets.zero,
                  ),
                ],
              ),
            ),
      ],
    );
  }
}

class MobileSftpHostKeySettingsSection extends StatelessWidget {
  const MobileSftpHostKeySettingsSection({
    required this.strings,
    required this.configured,
    required this.onPick,
    this.onClear,
    super.key,
  });

  final AppStrings strings;
  final bool configured;
  final VoidCallback onPick;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsCompactRow(
          icon: Icons.verified_user_outlined,
          title: strings.sftpHostKeySettings,
          subtitle: configured
              ? strings.sftpHostKeyConfigured
              : strings.sftpHostKeyNotConfigured,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                key: const ValueKey('settings-import-known-hosts'),
                tooltip: strings.importKnownHosts,
                onPressed: onPick,
                icon: const Icon(Icons.file_open_outlined, size: 16),
                constraints: const BoxConstraints.tightFor(
                  width: 34,
                  height: 38,
                ),
                padding: EdgeInsets.zero,
              ),
              if (configured)
                IconButton(
                  key: const ValueKey('settings-clear-known-hosts'),
                  tooltip: strings.clearKnownHosts,
                  onPressed: onClear,
                  icon: Icon(
                    Icons.delete_outline,
                    size: 16,
                    color: colorScheme.error,
                  ),
                  constraints: const BoxConstraints.tightFor(
                    width: 34,
                    height: 38,
                  ),
                  padding: EdgeInsets.zero,
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(32, 1, 4, 4),
          child: Text(
            strings.sftpHostKeyHint,
            style: textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontSize: 11,
              height: 1.15,
              fontWeight: FontWeight.w400,
            ),
          ),
        ),
      ],
    );
  }
}

class MobileCredentialEditorDialog extends StatefulWidget {
  const MobileCredentialEditorDialog({required this.strings, super.key});

  final AppStrings strings;

  @override
  State<MobileCredentialEditorDialog> createState() =>
      _MobileCredentialEditorDialogState();
}

class _MobileCredentialEditorDialogState
    extends State<MobileCredentialEditorDialog> {
  final referenceController = TextEditingController();
  final usernameController = TextEditingController();
  final passwordController = TextEditingController();
  final privateKeyController = TextEditingController();
  final passphraseController = TextEditingController();
  var usePrivateKey = false;
  String? errorText;

  @override
  void dispose() {
    referenceController.dispose();
    usernameController.dispose();
    passwordController.dispose();
    privateKeyController.dispose();
    passphraseController.dispose();
    super.dispose();
  }

  void save() {
    final reference = referenceController.text.trim();
    final username = usernameController.text.trim();
    if (reference.isEmpty) {
      setState(() => errorText = widget.strings.credentialReferenceRequired);
      return;
    }
    if (username.isEmpty) {
      setState(() => errorText = widget.strings.credentialUsernameRequired);
      return;
    }
    final privateKeyPem = privateKeyController.text.trim();
    if (usePrivateKey && privateKeyPem.isEmpty) {
      setState(() => errorText = widget.strings.credentialPrivateKeyRequired);
      return;
    }
    Navigator.of(context).pop(
      MobileCredentialDraft(
        reference: reference,
        username: username,
        password: passwordController.text,
        privateKeyPem: usePrivateKey ? privateKeyPem : null,
        passphrase: usePrivateKey ? passphraseController.text : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 22, vertical: 24),
      titlePadding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
      title: Text(
        widget.strings.addCredential,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w400),
      ),
      contentPadding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const ValueKey('credential-reference'),
              controller: referenceController,
              autofocus: true,
              textInputAction: TextInputAction.next,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w400),
              decoration: InputDecoration(
                labelText: widget.strings.credentialReference,
                errorText: errorText,
                errorStyle: const TextStyle(fontSize: 10),
              ),
              onChanged: (_) {
                if (errorText != null) setState(() => errorText = null);
              },
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('credential-username'),
              controller: usernameController,
              textInputAction: TextInputAction.next,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w400),
              decoration: InputDecoration(
                labelText: widget.strings.credentialUsername,
              ),
            ),
            const SizedBox(height: 8),
            DropdownButtonFormField<bool>(
              key: const ValueKey('credential-auth-type'),
              initialValue: usePrivateKey,
              decoration: InputDecoration(
                labelText: widget.strings.credentialAuthType,
              ),
              items: [
                DropdownMenuItem<bool>(
                  value: false,
                  child: Text(
                    widget.strings.credentialPasswordAuth,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                DropdownMenuItem<bool>(
                  value: true,
                  child: Text(
                    widget.strings.credentialPrivateKeyAuth,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
              onChanged: (value) {
                if (value == null) return;
                setState(() {
                  usePrivateKey = value;
                  errorText = null;
                });
              },
            ),
            const SizedBox(height: 8),
            if (!usePrivateKey)
              TextField(
                key: const ValueKey('credential-password'),
                controller: passwordController,
                obscureText: true,
                textInputAction: TextInputAction.done,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w400,
                ),
                decoration: InputDecoration(
                  labelText: widget.strings.credentialPassword,
                ),
                onSubmitted: (_) => save(),
              ),
            if (usePrivateKey) ...[
              TextField(
                key: const ValueKey('credential-private-key'),
                controller: privateKeyController,
                minLines: 4,
                maxLines: 8,
                textInputAction: TextInputAction.newline,
                style: const TextStyle(
                  fontSize: 11,
                  height: 1.1,
                  fontWeight: FontWeight.w400,
                ),
                decoration: InputDecoration(
                  labelText: widget.strings.credentialPrivateKey,
                  alignLabelWithHint: true,
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('credential-passphrase'),
                controller: passphraseController,
                obscureText: true,
                textInputAction: TextInputAction.done,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w400,
                ),
                decoration: InputDecoration(
                  labelText: widget.strings.credentialPassphrase,
                ),
                onSubmitted: (_) => save(),
              ),
            ],
          ],
        ),
      ),
      actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(widget.strings.credentialCancel),
        ),
        FilledButton(
          key: const ValueKey('credential-save'),
          onPressed: save,
          child: Text(widget.strings.credentialSave),
        ),
      ],
    );
  }
}

class MobileUpdateResultDialog extends StatelessWidget {
  const MobileUpdateResultDialog({
    required this.strings,
    required this.report,
    required this.onOpenDownloadPage,
    this.onDownloadUpdate,
    super.key,
  });

  final AppStrings strings;
  final MobileUpdateReport report;
  final VoidCallback onOpenDownloadPage;
  final VoidCallback? onDownloadUpdate;

  @override
  Widget build(BuildContext context) {
    final releaseNotes = report.releaseNotes?.trim();
    final message = report.hasUpdate
        ? strings.latestVersionFound('v${report.latestVersion}')
        : strings.alreadyLatestVersion;

    return AlertDialog(
      key: const ValueKey('mobile-update-dialog'),
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      titlePadding: const EdgeInsets.fromLTRB(24, 20, 24, 0),
      title: Text(
        strings.currentVersion,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w400),
      ),
      contentPadding: const EdgeInsets.fromLTRB(24, 16, 24, 4),
      content: SizedBox(
        width: double.infinity,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: (MediaQuery.sizeOf(context).height * 0.48)
                .clamp(260, 380)
                .toDouble(),
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  message,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w400,
                  ),
                ),
                if (report.hasUpdate && report.downloadFileName != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    report.downloadFileName!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
                if (report.hasUpdate && report.downloadUrl == null) ...[
                  const SizedBox(height: 8),
                  Text(
                    strings.updateApkUnavailable,
                    style: TextStyle(
                      fontSize: 11,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
                if (report.hasUpdate && releaseNotes != null) ...[
                  const SizedBox(height: 16),
                  Text(
                    strings.updateNotes,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    releaseNotes,
                    key: const ValueKey('mobile-update-notes'),
                    style: TextStyle(
                      fontSize: 11,
                      height: 1.35,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      actionsAlignment: MainAxisAlignment.end,
      actionsOverflowAlignment: OverflowBarAlignment.end,
      actionsPadding: const EdgeInsets.fromLTRB(12, 0, 8, 4),
      buttonPadding: const EdgeInsets.symmetric(horizontal: 6),
      actions: [
        if (report.hasUpdate)
          TextButton(
            key: const ValueKey('mobile-update-download'),
            onPressed: onDownloadUpdate,
            child: Text(strings.downloadUpdate),
          ),
        TextButton(
          key: const ValueKey('mobile-update-open-page'),
          onPressed: onOpenDownloadPage,
          child: Text(strings.openDownloadPage),
        ),
        TextButton(
          key: const ValueKey('mobile-update-confirm'),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(strings.confirm),
        ),
      ],
    );
  }
}

class _SettingsGroupLabel extends StatelessWidget {
  const _SettingsGroupLabel({required this.title});
  final String title;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 16, 12, 8),
    child: Text(title, style: Theme.of(context).textTheme.bodySmall),
  );
}

class SettingsCompactRow extends StatelessWidget {
  const SettingsCompactRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.trailing,
    super.key,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Widget trailing;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 56),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SectionHeader(icon: icon, title: title, dense: true),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontSize: 12,
                    height: 1.3,
                    fontWeight: FontWeight.w400,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          trailing,
        ],
      ),
    );
  }
}

class SettingsGroupCard extends StatelessWidget {
  const SettingsGroupCard({required this.children, super.key});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      decoration: BoxDecoration(
        color: colorScheme.surface,
        borderRadius: BorderRadius.circular(24),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.025),
            blurRadius: 14,
            offset: const Offset(0, 5),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          for (var index = 0; index < children.length; index += 1) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              child: children[index],
            ),
            if (index != children.length - 1)
              Divider(
                height: 1,
                thickness: 0.5,
                color: colorScheme.outlineVariant.withValues(alpha: 0.55),
              ),
          ],
        ],
      ),
    );
  }
}

class SettingsNumberInput extends StatefulWidget {
  const SettingsNumberInput({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.valueText,
    required this.hintText,
    required this.onSubmitted,
    this.suffixText,
    this.allowDecimal = false,
    this.allowEmpty = false,
    super.key,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String valueText;
  final String hintText;
  final String? suffixText;
  final bool allowDecimal;
  final bool allowEmpty;
  final ValueChanged<String> onSubmitted;

  @override
  State<SettingsNumberInput> createState() => _SettingsNumberInputState();
}

class _SettingsNumberInputState extends State<SettingsNumberInput> {
  late final TextEditingController controller;
  late final FocusNode focusNode;

  @override
  void initState() {
    super.initState();
    controller = TextEditingController(text: widget.valueText);
    focusNode = FocusNode();
  }

  @override
  void didUpdateWidget(covariant SettingsNumberInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!focusNode.hasFocus && controller.text != widget.valueText) {
      controller.text = widget.valueText;
    }
  }

  @override
  void dispose() {
    controller.dispose();
    focusNode.dispose();
    super.dispose();
  }

  void commit({bool unfocus = true}) {
    final value = controller.text.trim();
    if (value.isNotEmpty || widget.allowEmpty) {
      widget.onSubmitted(value);
    }
    if (unfocus) {
      focusNode.unfocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 56),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SectionHeader(
                  icon: widget.icon,
                  title: widget.title,
                  dense: true,
                ),
                const SizedBox(height: 2),
                Text(
                  widget.subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: widget.suffixText == null ? 76 : 98,
            child: TextField(
              controller: controller,
              focusNode: focusNode,
              textAlign: TextAlign.right,
              keyboardType: TextInputType.numberWithOptions(
                decimal: widget.allowDecimal,
              ),
              inputFormatters: [
                if (widget.allowDecimal)
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
                else
                  FilteringTextInputFormatter.digitsOnly,
              ],
              style: const TextStyle(
                fontSize: 15,
                height: 1.3,
                fontWeight: FontWeight.w400,
              ),
              decoration: InputDecoration(
                hintText: widget.hintText,
                suffixText: widget.suffixText,
                suffixStyle: TextStyle(
                  color: colorScheme.onSurfaceVariant,
                  fontSize: 11,
                  fontWeight: FontWeight.w400,
                ),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 10,
                ),
              ),
              onChanged: (_) => commit(unfocus: false),
              onSubmitted: (_) => commit(),
              onEditingComplete: () => commit(),
              onTapOutside: (_) => commit(),
            ),
          ),
        ],
      ),
    );
  }
}

class SettingsSwitchTile extends StatelessWidget {
  const SettingsSwitchTile({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
    super.key,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 42),
      child: Row(
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(right: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.titleSmall?.copyWith(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w400,
                      height: 1.1,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontSize: 11,
                      height: 1.16,
                    ),
                  ),
                ],
              ),
            ),
          ),
          Transform.scale(
            scale: 0.76,
            child: Switch.adaptive(value: value, onChanged: onChanged),
          ),
        ],
      ),
    );
  }
}

class LanguageMenu extends StatelessWidget {
  const LanguageMenu({
    required this.strings,
    required this.language,
    required this.onLanguageChanged,
    super.key,
  });

  final AppStrings strings;
  final AppLanguage language;
  final ValueChanged<AppLanguage> onLanguageChanged;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return PopupMenuButton<AppLanguage>(
      tooltip: strings.languageLabel,
      initialValue: language,
      onSelected: onLanguageChanged,
      itemBuilder: (context) => [
        PopupMenuItem(
          value: AppLanguage.zh,
          height: 36,
          child: Text(strings.chinese, style: const TextStyle(fontSize: 12)),
        ),
        PopupMenuItem(
          value: AppLanguage.en,
          height: 36,
          child: Text(strings.english, style: const TextStyle(fontSize: 12)),
        ),
      ],
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: colorScheme.outlineVariant),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.language, color: colorScheme.onSurfaceVariant, size: 13),
            const SizedBox(width: 4),
            Text(
              language == AppLanguage.zh ? strings.chinese : strings.english,
              style: TextStyle(
                color: colorScheme.onSurfaceVariant,
                fontSize: 11,
                fontWeight: FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class SectionHeader extends StatelessWidget {
  const SectionHeader({
    required this.icon,
    required this.title,
    this.trailing,
    this.trailingWidget,
    this.dense = false,
    super.key,
  });

  final IconData icon;
  final String title;
  final String? trailing;
  final Widget? trailingWidget;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Row(
      children: [
        Container(
          width: dense ? 28 : 32,
          height: dense ? 28 : 32,
          decoration: BoxDecoration(
            color: colorScheme.secondaryContainer,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(
            icon,
            size: dense ? 17 : 20,
            color: colorScheme.onSecondaryContainer,
          ),
        ),
        SizedBox(width: dense ? 10 : 12),
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: dense
                ? textTheme.titleSmall?.copyWith(
                    fontSize: 14,
                    fontWeight: FontWeight.w400,
                    height: 1.3,
                  )
                : textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w400),
          ),
        ),
        if (trailingWidget != null)
          trailingWidget!
        else if (trailing != null)
          Text(
            trailing!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: (dense ? textTheme.labelMedium : textTheme.labelLarge)
                ?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontSize: dense ? 12 : null,
                  fontWeight: FontWeight.w400,
                ),
          ),
      ],
    );
  }
}

class EmptyQueueCard extends StatelessWidget {
  const EmptyQueueCard({required this.strings, super.key});

  final AppStrings strings;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 36),
      decoration: BoxDecoration(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(28),
      ),
      child: Column(
        children: [
          Container(
            width: 80,
            height: 80,
            decoration: BoxDecoration(
              color: colorScheme.primaryContainer.withValues(alpha: 0.65),
              borderRadius: BorderRadius.circular(28),
            ),
            child: Icon(
              Icons.downloading_rounded,
              size: 36,
              color: colorScheme.onPrimaryContainer,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            strings.noQueuedTasks,
            style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w400),
          ),
          const SizedBox(height: 4),
          Text(
            strings.noQueuedTasksHint,
            textAlign: TextAlign.center,
            style: textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

enum _TaskMenuAction {
  primary,
  openFile,
  shareFile,
  properties,
  copySource,
  redownload,
  remove,
}

class DownloadTaskCard extends StatelessWidget {
  const DownloadTaskCard({
    required this.strings,
    required this.task,
    required this.onToggle,
    required this.onStart,
    required this.onPause,
    required this.onRemove,
    required this.onCopySource,
    required this.onShowProperties,
    required this.onOpenDetails,
    required this.onOpenFile,
    required this.onShareFile,
    required this.onRedownload,
    super.key,
  });

  final AppStrings strings;
  final DownloadTask task;
  final VoidCallback onToggle;
  final VoidCallback onStart;
  final VoidCallback onPause;
  final VoidCallback onRemove;
  final VoidCallback onCopySource;
  final VoidCallback onShowProperties;
  final VoidCallback onOpenDetails;
  final VoidCallback onOpenFile;
  final VoidCallback onShareFile;
  final VoidCallback onRedownload;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final progress = _taskProgressValue(task);
    final visualState = _taskVisualState(task);
    final accentColor = _taskStateAccent(visualState, colorScheme);
    final backgroundColor = _taskStateBackground(visualState, colorScheme);

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        clipBehavior: Clip.antiAlias,
        color: backgroundColor,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: InkWell(
          onTap: task.hasTorrentFolder
              ? onOpenDetails
              : task.canPause || task.canRun
              ? onToggle
              : null,
          onLongPress: () => _showActions(context),
          child: Stack(
            children: [
              if (visualState == DownloadState.running && progress > 0)
                Positioned.fill(
                  child: FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: progress,
                    // 作者: long
                    // 下载中的任务以整行背景承载实时进度，列表快速扫视时不需要先找细小进度条。
                    child: ColoredBox(color: _taskProgressFill(colorScheme)),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Container(
                      width: 34,
                      height: 46,
                      decoration: BoxDecoration(
                        color: colorScheme.surface.withValues(alpha: 0.85),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(
                        task.hasTorrentFolder
                            ? Icons.folder_outlined
                            : _taskStateIcon(visualState),
                        size: 19,
                        color: accentColor,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  _taskOutputFileName(task),
                                  key: ValueKey('task-name-${task.id}'),
                                  softWrap: true,
                                  overflow: TextOverflow.visible,
                                  style: textTheme.titleSmall?.copyWith(
                                    fontSize: 14,
                                    height: 1.2,
                                    color: colorScheme.onSurface,
                                    fontWeight: FontWeight.w400,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 5),
                              _TaskStatePill(
                                label:
                                    visualState == DownloadState.running &&
                                        task.totalBytes != null
                                    ? '${(progress * 100).round()}%'
                                    : strings.stateLabel(task.state),
                                color: accentColor,
                              ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          _TaskCardStatusRow(strings: strings, task: task),
                          const SizedBox(height: 2),
                          _TaskCardMetricsRow(strings: strings, task: task),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showActions(BuildContext context) async {
    final overlay = Navigator.of(context).overlay?.context.findRenderObject();
    final cardBox = context.findRenderObject();
    if (overlay is! RenderBox || cardBox is! RenderBox) {
      return;
    }

    final cardOffset = cardBox.localToGlobal(Offset.zero, ancestor: overlay);
    final cardSize = cardBox.size;
    // 作者: long
    // 任务快捷菜单跟随被长按的任务卡片，下边缘作为锚点，避免打断用户对当前任务的上下文判断。
    final position = RelativeRect.fromLTRB(
      cardOffset.dx + cardSize.width - 220,
      cardOffset.dy + cardSize.height + 4,
      overlay.size.width - cardOffset.dx - cardSize.width + 8,
      overlay.size.height - cardOffset.dy,
    );

    PopupMenuItem<_TaskMenuAction> item({
      required _TaskMenuAction value,
      required IconData icon,
      required String label,
      bool destructive = false,
    }) {
      final foreground = destructive
          ? Theme.of(context).colorScheme.error
          : Theme.of(context).colorScheme.onSurface;

      return PopupMenuItem<_TaskMenuAction>(
        value: value,
        height: 46,
        child: Row(
          children: [
            Icon(icon, size: 20, color: foreground),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: foreground,
                  fontSize: 14,
                  fontWeight: FontWeight.w400,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final primaryLabel = task.canPause
        ? strings.pause
        : task.state == DownloadState.paused
        ? strings.resume
        : task.state == DownloadState.failed
        ? strings.retry
        : task.state == DownloadState.handedOff
        ? strings.redownload
        : strings.start;
    final primaryIcon = task.canPause
        ? Icons.pause
        : task.state == DownloadState.failed ||
              task.state == DownloadState.handedOff
        ? Icons.refresh
        : Icons.play_arrow;

    final action = await showMenu<_TaskMenuAction>(
      context: context,
      position: position,
      color: Theme.of(context).colorScheme.surface,
      constraints: const BoxConstraints(minWidth: 196, maxWidth: 220),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      items: [
        item(
          value: _TaskMenuAction.primary,
          icon: primaryIcon,
          label: primaryLabel,
        ),
        item(
          value: _TaskMenuAction.openFile,
          icon: Icons.folder_outlined,
          label: strings.openFile,
        ),
        item(
          value: _TaskMenuAction.copySource,
          icon: Icons.copy,
          label: strings.copyDownloadLink,
        ),
        item(
          value: _TaskMenuAction.shareFile,
          icon: Icons.share_outlined,
          label: strings.shareFile,
        ),
        item(
          value: _TaskMenuAction.properties,
          icon: Icons.info_outline,
          label: strings.properties,
        ),
        item(
          value: _TaskMenuAction.redownload,
          icon: Icons.restart_alt,
          label: strings.redownload,
        ),
        item(
          value: _TaskMenuAction.remove,
          icon: Icons.delete_outline,
          label: strings.remove,
          destructive: true,
        ),
      ],
    );

    switch (action) {
      case _TaskMenuAction.primary:
        if (task.canPause) {
          onPause();
        } else if (task.canRun) {
          onStart();
        } else {
          onRedownload();
        }
        break;
      case _TaskMenuAction.openFile:
        onOpenFile();
        break;
      case _TaskMenuAction.copySource:
        onCopySource();
        break;
      case _TaskMenuAction.shareFile:
        onShareFile();
        break;
      case _TaskMenuAction.properties:
        onShowProperties();
        break;
      case _TaskMenuAction.redownload:
        onRedownload();
        break;
      case _TaskMenuAction.remove:
        onRemove();
        break;
      case null:
        break;
    }
  }
}

class _TaskCardStatusRow extends StatelessWidget {
  const _TaskCardStatusRow({required this.strings, required this.task});

  final AppStrings strings;
  final DownloadTask task;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isRunning = task.state == DownloadState.running;
    final trailing = _taskCardTrailingValue(strings, task);
    final trailingStyle = textTheme.labelSmall?.copyWith(
      color: isRunning ? colorScheme.primary : colorScheme.onSurfaceVariant,
      fontSize: 11,
      height: 1.35,
      fontWeight: FontWeight.w400,
    );

    return Row(
      children: [
        Expanded(
          child: Text(
            _taskSubtitle(strings, task),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontSize: 11,
              height: 1.35,
              fontWeight: FontWeight.w400,
            ),
          ),
        ),
        const SizedBox(width: 6),
        Flexible(
          flex: 2,
          child: Text(
            trailing,
            key: ValueKey(
              isRunning
                  ? 'task-live-speed-${task.id}'
                  : 'task-state-indicator-${task.id}',
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.end,
            style: trailingStyle,
          ),
        ),
      ],
    );
  }
}

class _TaskCardMetricsRow extends StatelessWidget {
  const _TaskCardMetricsRow({required this.strings, required this.task});

  final AppStrings strings;
  final DownloadTask task;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final values = _taskCardMetricValues(strings, task);
    final style = textTheme.labelSmall?.copyWith(
      color: colorScheme.onSurfaceVariant,
      fontSize: 11,
      height: 1.35,
      fontWeight: FontWeight.w400,
    );

    return Row(
      children: [
        for (var index = 0; index < values.length; index++) ...[
          if (index > 0) const SizedBox(width: 6),
          Expanded(
            flex: values.length == 3
                ? (index == 0
                      ? 7
                      : index == 1
                      ? 5
                      : 6)
                : index == values.length - 1
                ? 5
                : 7,
            child: Text(
              values[index],
              key: index == values.length - 1
                  ? ValueKey('task-size-${task.id}')
                  : null,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: index == values.length - 1
                  ? TextAlign.end
                  : TextAlign.start,
              style: index == values.length - 1
                  ? style?.copyWith(color: colorScheme.onSurface)
                  : style,
            ),
          ),
        ],
      ],
    );
  }
}

String _taskCardTrailingValue(AppStrings strings, DownloadTask task) {
  return switch (task.state) {
    DownloadState.running => _formatSpeed(task.currentSpeedBytesPerSecond),
    DownloadState.queued => strings.waitingStart,
    DownloadState.paused => strings.stateLabel(task.state),
    DownloadState.finished =>
      '${strings.endTime} ${_formatDateTime(task.finishedAt)}',
    DownloadState.handedOff =>
      '${strings.handedOffAt} ${_formatDateTime(task.handedOffAt ?? task.updatedAt)} · ${_handoffBackendLabel(strings, task)}',
    DownloadState.failed =>
      '${strings.failedAt} ${_formatDateTime(task.updatedAt)}',
  };
}

List<String> _taskCardMetricValues(AppStrings strings, DownloadTask task) {
  return switch (task.state) {
    DownloadState.running => [
      '${strings.start} ${_formatDateTime(task.startedAt)}',
      '${strings.totalElapsed} ${_formatDuration(task.elapsed)}',
      _formatBytePair(task),
    ],
    DownloadState.queued => [
      '${strings.queuedAt} ${_formatDateTime(task.createdAt)}',
      _formatBytePair(task),
    ],
    DownloadState.paused => [
      '${strings.start} ${_formatDateTime(task.startedAt)}',
      '${strings.totalElapsed} ${_formatDuration(task.elapsed)}',
      _formatBytePair(task),
    ],
    DownloadState.finished => [
      '${strings.start} ${_formatDateTime(task.startedAt)}',
      '${strings.totalElapsed} ${_formatDuration(task.elapsed)}',
      _formatBytePair(task),
    ],
    DownloadState.handedOff => [
      '${strings.handedOffAt} ${_formatDateTime(task.handedOffAt ?? task.updatedAt)}',
      _handoffBackendLabel(strings, task),
      _formatBytePair(task),
    ],
    DownloadState.failed => [
      '${strings.failedAt} ${_formatDateTime(task.updatedAt)}',
      '${strings.totalElapsed} ${_formatDuration(_taskCardElapsed(task))}',
      _formatBytePair(task),
    ],
  };
}

String _handoffBackendLabel(AppStrings strings, DownloadTask task) {
  return switch (task.handoffBackend) {
    'android-external-app' =>
      strings.language == AppLanguage.zh
          ? 'Android 外部客户端'
          : 'Android external app',
    'amule-cli' || 'amule' => 'aMule',
    'system-handler' || 'system-handoff' =>
      strings.language == AppLanguage.zh ? '系统处理程序' : 'System handler',
    _ => strings.language == AppLanguage.zh ? '外部客户端' : 'External client',
  };
}

Duration? _taskCardElapsed(DownloadTask task) {
  // 作者: long
  // 失败任务的 updatedAt 是最后一次失败落点，列表耗时必须冻结在该时刻，不能继续按当前时间增长。
  if (task.state != DownloadState.failed || task.startedAt == null) {
    return task.elapsed;
  }
  final elapsed = task.updatedAt.difference(task.startedAt!);
  return elapsed.isNegative ? Duration.zero : elapsed;
}

class _TaskStatePill extends StatelessWidget {
  const _TaskStatePill({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: color,
          fontSize: 11,
          height: 1,
          fontWeight: FontWeight.w400,
        ),
      ),
    );
  }
}

class TaskDetailChip extends StatelessWidget {
  const TaskDetailChip({
    required this.icon,
    required this.iconColor,
    required this.text,
    required this.tooltip,
    required this.style,
    super.key,
  });

  final IconData icon;
  final Color iconColor;
  final String text;
  final String tooltip;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Semantics(
        label: '$tooltip $text',
        child: ExcludeSemantics(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13, color: iconColor),
              const SizedBox(width: 3),
              Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class TaskActionsSheet extends StatelessWidget {
  const TaskActionsSheet({
    required this.strings,
    required this.task,
    required this.onCopySource,
    required this.onShowProperties,
    required this.onOpenFile,
    required this.onShareFile,
    required this.onRedownload,
    required this.onPause,
    required this.onStart,
    required this.onRemove,
    super.key,
  });

  final AppStrings strings;
  final DownloadTask task;
  final VoidCallback onCopySource;
  final VoidCallback onShowProperties;
  final VoidCallback onOpenFile;
  final VoidCallback onShareFile;
  final VoidCallback onRedownload;
  final VoidCallback onPause;
  final VoidCallback onStart;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              strings.taskActions,
              style: textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w400,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              _taskOutputFileName(task),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w400,
              ),
            ),
            const SizedBox(height: 14),
            LayoutBuilder(
              builder: (context, constraints) {
                final itemWidth = (constraints.maxWidth - 8) / 2;

                Widget action({
                  required IconData icon,
                  required String label,
                  required VoidCallback onTap,
                  bool destructive = false,
                }) {
                  return SizedBox(
                    width: itemWidth,
                    child: TaskActionButton(
                      icon: icon,
                      label: label,
                      onTap: onTap,
                      destructive: destructive,
                    ),
                  );
                }

                return Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    action(
                      icon: Icons.link,
                      label: strings.copyDownloadLink,
                      onTap: onCopySource,
                    ),
                    action(
                      icon: Icons.info_outline,
                      label: strings.properties,
                      onTap: onShowProperties,
                    ),
                    action(
                      icon: Icons.open_in_new,
                      label: strings.openFile,
                      onTap: onOpenFile,
                    ),
                    action(
                      icon: Icons.ios_share,
                      label: strings.shareFile,
                      onTap: onShareFile,
                    ),
                    action(
                      icon: Icons.restart_alt,
                      label: strings.redownload,
                      onTap: onRedownload,
                    ),
                    if (task.canPause)
                      action(
                        icon: Icons.pause,
                        label: strings.pause,
                        onTap: onPause,
                      ),
                    if (task.canRun)
                      action(
                        icon: Icons.play_arrow,
                        label: task.state == DownloadState.paused
                            ? strings.resume
                            : strings.start,
                        onTap: onStart,
                      ),
                    action(
                      icon: Icons.delete_outline,
                      label: strings.remove,
                      onTap: onRemove,
                      destructive: true,
                    ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class TaskActionButton extends StatelessWidget {
  const TaskActionButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.destructive = false,
    super.key,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foreground = destructive ? colorScheme.error : colorScheme.onSurface;

    return Material(
      color: destructive
          ? colorScheme.errorContainer.withValues(alpha: 0.22)
          : colorScheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Icon(icon, size: 18, color: foreground),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: foreground,
                      fontSize: 13,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

typedef TorrentFileProgressLoader =
    Future<List<int?>> Function(
      DownloadTask task,
      List<TorrentFileEntry> files,
    );

Future<List<int?>> _loadTorrentFileProgress(
  DownloadTask task,
  List<TorrentFileEntry> files,
) async {
  if (task.state == DownloadState.finished) {
    return files.map<int?>((file) => file.size).toList(growable: false);
  }
  if (task.state == DownloadState.queued) {
    return List<int?>.filled(files.length, 0, growable: false);
  }

  try {
    final values = await _storageChannel
        .invokeListMethod<Object?>('getAllocatedFileBytes', {
          'paths': files
              .map((file) => _torrentFileOutputPath(task, file))
              .toList(growable: false),
        });
    if (values == null || values.length != files.length) {
      return List<int?>.filled(files.length, null, growable: false);
    }
    return List<int?>.generate(files.length, (index) {
      final value = values[index];
      if (value is! num || value < 0) return null;
      return value.toInt().clamp(0, files[index].size).toInt();
    }, growable: false);
  } on PlatformException {
    return List<int?>.filled(files.length, null, growable: false);
  } on MissingPluginException {
    return List<int?>.filled(files.length, null, growable: false);
  }
}

class TorrentFolderPage extends StatefulWidget {
  const TorrentFolderPage({
    required this.strings,
    required this.controller,
    required this.task,
    this.loadFileProgress = _loadTorrentFileProgress,
    super.key,
  });

  final AppStrings strings;
  final DownloadController controller;
  final DownloadTask task;
  final TorrentFileProgressLoader loadFileProgress;

  @override
  State<TorrentFolderPage> createState() => _TorrentFolderPageState();
}

class _TorrentFolderPageState extends State<TorrentFolderPage> {
  late DownloadTask task = widget.task;
  Timer? _refreshTimer;
  var _fileDownloadedBytes = <int, int?>{};
  var _fileSpeeds = <int, int>{};
  DateTime? _lastFileProgressAt;
  bool _loadingFileProgress = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshFileProgress(task));
    _refreshTimer = Timer.periodic(
      const Duration(milliseconds: 750),
      (_) => _refreshTask(),
    );
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant TorrentFolderPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.task.id != widget.task.id) {
      _fileDownloadedBytes = <int, int?>{};
      _fileSpeeds = <int, int>{};
      _lastFileProgressAt = null;
    }
    // 作者: long
    // 队列轮询可能在详情页仍打开时替换父级任务快照；同步 widget.task 才能让完成/失败等状态及时反映到文件指标。
    task = widget.task;
    unawaited(_refreshFileProgress(task));
  }

  void _refreshTask() {
    DownloadTask? latest;
    for (final candidate in widget.controller.tasks) {
      if (candidate.id == task.id) {
        latest = candidate;
        break;
      }
    }
    if (latest == null || !mounted) return;
    setState(() {
      task = latest!;
    });
    unawaited(_refreshFileProgress(latest));
  }

  Future<void> _refreshFileProgress(DownloadTask snapshot) async {
    if (_loadingFileProgress) return;
    _loadingFileProgress = true;
    try {
      final files = snapshot.selectedTorrentFiles;
      final values = await widget.loadFileProgress(snapshot, files);
      if (!mounted || task.id != snapshot.id) return;

      final now = DateTime.now();
      final previousAt = _lastFileProgressAt;
      final elapsedSeconds = previousAt == null
          ? 0.0
          : now.difference(previousAt).inMicroseconds / 1000000;
      final downloaded = <int, int?>{};
      final speeds = <int, int>{};
      for (var index = 0; index < files.length; index += 1) {
        final file = files[index];
        final current = index < values.length ? values[index] : null;
        downloaded[file.index] = current;
        final previous = _fileDownloadedBytes[file.index];
        speeds[file.index] =
            snapshot.state == DownloadState.running &&
                current != null &&
                previous != null &&
                current >= previous &&
                elapsedSeconds > 0
            ? ((current - previous) / elapsedSeconds).round()
            : 0;
      }

      setState(() {
        _fileDownloadedBytes = downloaded;
        _fileSpeeds = speeds;
        _lastFileProgressAt = now;
      });
    } finally {
      _loadingFileProgress = false;
    }
  }

  Future<void> _openTorrentFile(TorrentFileEntry file) async {
    final path = _torrentFileOutputPath(task, file);
    final diskFile = File(path);
    if (!await diskFile.exists()) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(widget.strings.fileNotFound)));
      return;
    }

    final result = await OpenFilex.open(path);
    if (!mounted || result.type == ResultType.done) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          result.message.isEmpty
              ? widget.strings.openFileFailed
              : result.message,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final files = task.selectedTorrentFiles;
    final visualState = _taskVisualState(task);
    final progress = _taskProgressValue(task);
    final accentColor = _taskStateAccent(visualState, colorScheme);
    final backgroundColor = _taskStateBackground(visualState, colorScheme);

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 64,
        title: Text(widget.strings.resourceDetails),
      ),
      body: SafeArea(
        child: ListView.builder(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 24),
          itemCount: files.length + 1,
          itemBuilder: (context, index) {
            if (index == 0) {
              return Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Material(
                  clipBehavior: Clip.antiAlias,
                  color: backgroundColor,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                    side: BorderSide(
                      color: _taskStateBorder(visualState, colorScheme),
                    ),
                  ),
                  child: Stack(
                    children: [
                      if (visualState == DownloadState.running && progress > 0)
                        Positioned.fill(
                          child: FractionallySizedBox(
                            alignment: Alignment.centerLeft,
                            widthFactor: progress,
                            // 作者: long
                            // 文件夹页沿用队列页的整行进度背景，用户进入详情后仍能立刻判断总任务推进情况。
                            child: ColoredBox(
                              color: _taskProgressFill(colorScheme),
                            ),
                          ),
                        ),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 7,
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 28,
                              height: 28,
                              decoration: BoxDecoration(
                                color: colorScheme.surface,
                                borderRadius: BorderRadius.circular(7),
                              ),
                              child: Icon(
                                Icons.folder_outlined,
                                size: 16,
                                color: accentColor,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    widget.strings.metadataDirectory,
                                    style: textTheme.labelSmall?.copyWith(
                                      color: colorScheme.onSurfaceVariant,
                                      fontSize: 11,
                                      height: 1,
                                      fontWeight: FontWeight.w400,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Expanded(
                                        child: Text(
                                          task.torrentFolderName,
                                          key: const ValueKey(
                                            'torrent-folder-name',
                                          ),
                                          softWrap: true,
                                          overflow: TextOverflow.visible,
                                          style: textTheme.titleSmall?.copyWith(
                                            fontSize: 14,
                                            height: 1.2,
                                            color: colorScheme.onSurface,
                                            fontWeight: FontWeight.w400,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 5),
                                      _TaskStatePill(
                                        label:
                                            '${widget.strings.stateLabel(task.state)} ${(progress * 100).round()}%',
                                        color: accentColor,
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 3),
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          '${protocolLabel(task.protocol)} · ${widget.strings.torrentSelectedCount(files.length)}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: textTheme.labelSmall?.copyWith(
                                            color: colorScheme.onSurfaceVariant,
                                            fontSize: 11,
                                            height: 1,
                                            fontWeight: FontWeight.w400,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        _taskCardTrailingValue(
                                          widget.strings,
                                          task,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: textTheme.labelSmall?.copyWith(
                                          color:
                                              visualState ==
                                                  DownloadState.running
                                              ? colorScheme.primary
                                              : colorScheme.onSurfaceVariant,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w400,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          _formatBytePair(task),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: textTheme.labelSmall?.copyWith(
                                            color: colorScheme.onSurface,
                                            fontSize: 11.5,
                                            height: 1,
                                            fontWeight: FontWeight.w400,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        _formatDuration(task.elapsed),
                                        maxLines: 1,
                                        style: textTheme.labelSmall?.copyWith(
                                          color: colorScheme.onSurfaceVariant,
                                          fontSize: 11,
                                          height: 1,
                                          fontWeight: FontWeight.w400,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    widget.strings.torrentFileProgressHint,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: textTheme.labelSmall?.copyWith(
                                      color: colorScheme.onSurfaceVariant,
                                      fontSize: 11,
                                      height: 1,
                                      fontWeight: FontWeight.w400,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }

            final file = files[index - 1];
            final metrics = _torrentFileMetrics(
              task,
              file,
              _fileDownloadedBytes[file.index],
              _fileSpeeds[file.index],
            );
            return _TorrentFileRow(
              strings: widget.strings,
              task: task,
              file: file,
              metrics: metrics,
              onTap: () => _openTorrentFile(file),
            );
          },
        ),
      ),
    );
  }
}

class _TorrentFileRow extends StatelessWidget {
  const _TorrentFileRow({
    required this.strings,
    required this.task,
    required this.file,
    required this.metrics,
    required this.onTap,
  });

  final AppStrings strings;
  final DownloadTask task;
  final TorrentFileEntry file;
  final _TorrentFileMetrics metrics;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final visualState = _taskVisualState(task);
    final accentColor = _taskStateAccent(visualState, colorScheme);
    final foreground = colorScheme.onSurface;
    final backgroundColor = _taskStateBackground(visualState, colorScheme);
    final format = _torrentFileFormat(file.path) ?? strings.unknownFileFormat;

    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Material(
        clipBehavior: Clip.antiAlias,
        color: backgroundColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: _taskStateBorder(visualState, colorScheme)),
        ),
        child: InkWell(
          onTap: onTap,
          child: Stack(
            children: [
              if (visualState == DownloadState.running &&
                  (metrics.progress ?? 0) > 0)
                Positioned.fill(
                  child: FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: metrics.progress,
                    child: ColoredBox(color: _taskProgressFill(colorScheme)),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Row(
                  children: [
                    Container(
                      width: 25,
                      height: 25,
                      decoration: BoxDecoration(
                        color: colorScheme.surface,
                        borderRadius: BorderRadius.circular(7),
                      ),
                      child: Icon(
                        Icons.insert_drive_file_outlined,
                        size: 14,
                        color: accentColor,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: Text(
                                  file.name,
                                  key: ValueKey(
                                    'torrent-detail-file-name-${file.index}',
                                  ),
                                  softWrap: true,
                                  overflow: TextOverflow.visible,
                                  style: textTheme.titleSmall?.copyWith(
                                    color: foreground,
                                    fontSize: 11.5,
                                    height: 1.2,
                                    fontWeight: FontWeight.w400,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  Text(
                                    metrics.progress == null
                                        ? '--'
                                        : '${(metrics.progress! * 100).round()}%',
                                    maxLines: 1,
                                    style: textTheme.labelSmall?.copyWith(
                                      color: foreground,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w400,
                                    ),
                                  ),
                                  if (visualState == DownloadState.running) ...[
                                    const SizedBox(height: 2),
                                    Text(
                                      _formatSpeed(metrics.speedBytesPerSecond),
                                      key: ValueKey(
                                        'torrent-detail-file-speed-${file.index}',
                                      ),
                                      maxLines: 1,
                                      style: textTheme.labelSmall?.copyWith(
                                        color: colorScheme.onSurfaceVariant,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w400,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ],
                          ),
                          if (file.path != file.name) ...[
                            const SizedBox(height: 3),
                            Text(
                              file.path,
                              key: ValueKey(
                                'torrent-detail-file-path-${file.index}',
                              ),
                              softWrap: true,
                              overflow: TextOverflow.visible,
                              style: textTheme.labelSmall?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                                fontSize: 11,
                                height: 1.15,
                                fontWeight: FontWeight.w400,
                              ),
                            ),
                          ],
                          const SizedBox(height: 4),
                          Wrap(
                            spacing: 10,
                            runSpacing: 3,
                            children: [
                              Text(
                                '${strings.fileFormat}: $format',
                                style: textTheme.labelSmall?.copyWith(
                                  color: colorScheme.onSurfaceVariant,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w400,
                                ),
                              ),
                              Text(
                                '${strings.fileSize}: ${formatBytes(file.size)}',
                                style: textTheme.labelSmall?.copyWith(
                                  color: colorScheme.onSurfaceVariant,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w400,
                                ),
                              ),
                              Text(
                                '${strings.downloadedSize}: ${metrics.downloadedBytes == null ? '--' : formatBytes(metrics.downloadedBytes)} / ${formatBytes(file.size)}',
                                key: ValueKey(
                                  'torrent-detail-file-downloaded-${file.index}',
                                ),
                                style: textTheme.labelSmall?.copyWith(
                                  color: foreground,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w400,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 5),
                    Icon(
                      Icons.visibility_outlined,
                      size: 14,
                      color: accentColor,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TorrentFileMetrics {
  const _TorrentFileMetrics({
    required this.downloadedBytes,
    required this.progress,
    required this.speedBytesPerSecond,
  });

  final int? downloadedBytes;
  final double? progress;
  final int speedBytesPerSecond;
}

_TorrentFileMetrics _torrentFileMetrics(
  DownloadTask task,
  TorrentFileEntry file,
  int? downloadedBytes,
  int? speedBytesPerSecond,
) {
  if (file.size <= 0) {
    return _TorrentFileMetrics(
      downloadedBytes: 0,
      progress: 0,
      speedBytesPerSecond: speedBytesPerSecond ?? 0,
    );
  }
  if (task.state == DownloadState.finished) {
    return _TorrentFileMetrics(
      downloadedBytes: file.size,
      progress: 1,
      speedBytesPerSecond: 0,
    );
  }

  // 作者: long
  // libtorrent 使用稀疏文件随机落盘，逻辑文件长度不能代表已下载量；这里只使用平台层统计的实际已写入稀疏数据区间。
  final current = downloadedBytes?.clamp(0, file.size).toInt();
  return _TorrentFileMetrics(
    downloadedBytes: current,
    progress: current == null ? null : current / file.size,
    speedBytesPerSecond: speedBytesPerSecond ?? 0,
  );
}

String _torrentFileOutputPath(DownloadTask task, TorrentFileEntry file) {
  return p.joinAll([
    task.outputFolder,
    ...file.path
        .replaceAll('\\', '/')
        .split('/')
        .where((part) => part.trim().isNotEmpty),
  ]);
}

class TaskPropertiesSheet extends StatelessWidget {
  const TaskPropertiesSheet({
    required this.strings,
    required this.task,
    required this.filePath,
    super.key,
  });

  final AppStrings strings;
  final DownloadTask task;
  final String filePath;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        children: [
          Text(
            strings.properties,
            style: Theme.of(
              context,
            ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w400),
          ),
          const SizedBox(height: 12),
          PropertyRow(
            label: strings.fileName,
            value: _taskOutputFileName(task),
          ),
          PropertyRow(label: strings.sourceLink, value: task.source),
          PropertyRow(label: strings.outputPath, value: filePath),
          PropertyRow(
            label: strings.protocol,
            value: protocolLabel(task.protocol),
          ),
          PropertyRow(label: strings.fileSize, value: _formatBytePair(task)),
          PropertyRow(
            label: strings.startTime,
            value: _formatDateTime(task.startedAt),
          ),
          PropertyRow(
            label: strings.endTime,
            value: _formatDateTime(task.finishedAt),
          ),
          PropertyRow(
            label: strings.totalElapsed,
            value: _formatDuration(task.elapsed),
          ),
          PropertyRow(
            label: _speedTooltip(strings, task),
            value: _formatSpeed(_visibleSpeedBytesPerSecond(task)),
          ),
          if (task.error != null && task.error!.trim().isNotEmpty)
            PropertyRow(label: strings.errorMessage, value: task.error!),
        ],
      ),
    );
  }
}

class PropertyRow extends StatelessWidget {
  const PropertyRow({required this.label, required this.value, super.key});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: textTheme.labelMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w400,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            value,
            style: textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurface,
              fontWeight: FontWeight.w400,
            ),
          ),
        ],
      ),
    );
  }
}

DownloadState _taskVisualState(DownloadTask task) {
  if (task.state == DownloadState.running) {
    return DownloadState.running;
  }
  return task.state;
}

double _taskProgressValue(DownloadTask task) {
  if (task.state == DownloadState.finished) {
    return 1;
  }
  final explicitProgress = task.progress;
  if (explicitProgress != null) {
    return explicitProgress.clamp(0.0, 1.0).toDouble();
  }
  final total = task.totalBytes;
  if (total == null || total <= 0) {
    return 0;
  }
  return (task.downloadedBytes / total).clamp(0.0, 1.0).toDouble();
}

IconData _taskStateIcon(DownloadState state) {
  return switch (state) {
    DownloadState.running => Icons.download_outlined,
    DownloadState.handedOff => Icons.open_in_new,
    DownloadState.finished => Icons.check,
    DownloadState.failed => Icons.warning_amber_rounded,
    DownloadState.paused => Icons.pause,
    DownloadState.queued => Icons.schedule,
  };
}

String _compactTaskSource(String source) {
  final normalized = source.trim();
  if (normalized.isEmpty) {
    return '--';
  }
  final uri = Uri.tryParse(normalized);
  if (uri != null && uri.host.isNotEmpty) {
    final path = uri.path.isEmpty ? '' : uri.path;
    return '${uri.host}$path';
  }
  return normalized;
}

Color _taskStateBackground(DownloadState state, ColorScheme colorScheme) {
  return Color.alphaBlend(
    _taskStateAccent(state, colorScheme).withValues(alpha: 0.045),
    colorScheme.surface,
  );
}

Color _taskProgressFill(ColorScheme colorScheme) {
  return colorScheme.primary.withValues(alpha: 0.12);
}

Color _taskStateBorder(DownloadState state, ColorScheme colorScheme) {
  return colorScheme.outlineVariant.withValues(alpha: 0.4);
}

Color _taskStateAccent(DownloadState state, ColorScheme colorScheme) {
  return switch (state) {
    DownloadState.running => colorScheme.primary,
    DownloadState.handedOff => colorScheme.onSurfaceVariant,
    DownloadState.finished =>
      colorScheme.brightness == Brightness.dark
          ? const Color(0xff9ad7a5)
          : const Color(0xff246b38),
    DownloadState.failed => colorScheme.error,
    DownloadState.paused =>
      colorScheme.brightness == Brightness.dark
          ? const Color(0xfff0c46a)
          : const Color(0xff7a5100),
    DownloadState.queued => colorScheme.onSurfaceVariant,
  };
}

String _formatBytePair(DownloadTask task) {
  final total = task.totalBytes;
  if (total == null) {
    return '${formatBytes(task.downloadedBytes)} / --';
  }
  return '${formatBytes(task.downloadedBytes)} / ${formatBytes(total)}';
}

String _taskOutputFileName(DownloadTask task) {
  if (task.hasTorrentFolder) {
    return task.torrentFolderName;
  }
  if (task.protocol != 'm3u8') {
    return task.fileName;
  }
  final extension = p.extension(task.fileName).toLowerCase();
  if (extension == '.mp4') {
    return task.fileName;
  }
  return '${p.basenameWithoutExtension(task.fileName)}.mp4';
}

String _taskSubtitle(AppStrings strings, DownloadTask task) {
  final error = task.error?.trim();
  if (error != null && error.isNotEmpty) {
    // 作者: long
    // 失败原因直接放在任务卡片第二行，用户无需先打开属性页；提示已经在控制器层脱敏并给出下一步动作。
    return error;
  }
  if (task.hasTorrentFolder) {
    return '${protocolLabel(task.protocol)} · ${strings.torrentSelectedCount(task.selectedTorrentFiles.length)} / ${task.torrentFiles.length} · ${_compactTaskSource(task.source)}';
  }
  return '${protocolLabel(task.protocol)} · ${_compactTaskSource(task.source)}';
}
