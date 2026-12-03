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
import 'src/core_bridge.dart';
import 'src/app_theme.dart';
import 'src/mobile_preferences.dart';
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
import 'src/torrent_progress.dart';
import 'src/batch_import_dialog.dart';
import 'src/queue_selection.dart';
import 'src/queue_order.dart';
import 'src/incoming_downloads.dart';
import 'src/maintenance_dialog.dart';
import 'src/scheduled_wakeup.dart';
export 'src/torrent_progress.dart' show TorrentFileProgressLoader;

part 'src/settings_ui.dart';
part 'src/new_task_ui.dart';
part 'src/task_ui.dart';
part 'src/queue_ui.dart';
part 'src/edit_task_ui.dart';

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
  AppLanguage language = AppLanguage.zh;
  try {
    final settings = await MobilePreferences.load();
    if (settings['fluxdown.language'] == 'en') language = AppLanguage.en;
  } catch (_) {
    /* 设置错误由下载主页的恢复入口报告。 */
  }
  runApp(
    FluxDownMobileApp(initialThemeMode: themeMode, initialLanguage: language),
  );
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
      ? '文件进度来自下载引擎，暂无有效数据时显示未知'
      : 'File progress comes from the engine; unavailable values remain unknown';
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
    this.initialLanguage = AppLanguage.zh,
    super.key,
  });

  final ThemeMode initialThemeMode;
  final AppLanguage initialLanguage;

  @override
  State<FluxDownMobileApp> createState() => _FluxDownMobileAppState();
}

class _FluxDownMobileAppState extends State<FluxDownMobileApp> {
  late AppLanguage language = widget.initialLanguage;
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
  Future<void>? _backgroundExpirationWork;
  late final _scheduledWakeup = ScheduledWakeup(_startDueScheduledTasks);
  final _scheduledStarts = <String>{};
  final backgroundService = MobileBackgroundService();
  final incomingDownloads = IncomingDownloads();
  final _rowValues = <String, ValueNotifier<DownloadTask>>{};
  Timer? _progressNotification;
  late final _runTracker = DownloadRunTracker(backgroundService);

  AppStrings get strings => widget.strings;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    backgroundService.setExpirationHandler(_expireBackground);
    _load();
  }

  Future<void> _expireBackground() async {
    _backgroundExpired = true;
    if (loading) return;
    if (_backgroundExpirationWork != null) return _backgroundExpirationWork;
    // 作者: long。批量暂停先取消传输，再持久化状态；暂停全部完成之前不能确认超时消息或恢复调度。
    final work = controller.operateMany(
      controller.tasks
          .where(
            (task) =>
                task.state == DownloadState.queued ||
                task.state == DownloadState.running,
          )
          .map((task) => task.id)
          .toList(),
      'pause',
    );
    _backgroundExpirationWork = work;
    try {
      await work;
      await backgroundService.acknowledgeExpiration();
    } finally {
      _backgroundExpirationWork = null;
    }
  }

  void _startDueScheduledTasks() {
    if (loading || _backgroundExpired || !mounted) return;
    // 作者: long。预约独立领取空闲槽位，不能等已有长批次全部完成；核心仍原子核对时间、暂停和总并发。
    final tasks = controller.tasks;
    final available =
        queueConcurrency -
        {
          ..._scheduledStarts,
          ...tasks
              .where((task) => task.state == DownloadState.running)
              .map((task) => task.id),
        }.length;
    for (final task
        in tasks
            .where(
              (task) =>
                  task.state == DownloadState.queued &&
                  task.scheduledAt != null &&
                  task.readyToStart &&
                  !_scheduledStarts.contains(task.id),
            )
            .take(available.clamp(0, queueConcurrency))) {
      _scheduledStarts.add(task.id);
      unawaited(
        _runTracker
            .run(
              () => controller.start(
                task.id,
                manual: false,
                concurrency: queueConcurrency,
                maxRetries: retryAttempts,
                speedLimitKbps: speedLimitKbps,
                threadCount: downloadThreadCount,
                onTorrentMetadata: selectTorrentFiles,
              ),
            )
            .catchError((Object error) {
              if (mounted) _showSnack('预约任务启动失败，请重试');
            })
            .whenComplete(() {
              _scheduledStarts.remove(task.id);
              if (mounted) _refreshScheduledWakeup();
            }),
      );
    }
    _refreshScheduledWakeup();
  }

  void _refreshScheduledWakeup() {
    if (!mounted) return;
    _scheduledWakeup.update(
      controller.tasks,
      queueConcurrency,
      _scheduledStarts,
      enabled: !loading && !_backgroundExpired,
    );
  }

  Future<void> _resumeForeground() async {
    try {
      if (await backgroundService.pendingExpiration() || _backgroundExpired) {
        await _expireBackground();
      }
      if (!mounted || loading) return;
      _backgroundExpired = false;
      await backgroundService.endIosBackgroundWindow();
      _scheduleQueue();
    } catch (_) {
      if (mounted) _showSnack('后台任务暂停保存失败，请检查存储后重试');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _progressNotification?.cancel();
    for (final value in _rowValues.values) {
      value.dispose();
    }
    _rowValues.clear();
    _scheduledWakeup.dispose();
    incomingDownloads.stop();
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
      unawaited(_resumeForeground());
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
      onRowProgress: _updateRows,
      rustBackend: rustBackend,
      credentialVault: credentialVault,
      rustQueuePath: p.join(documents.path, 'fluxdown', 'rust-queue.json'),
    );
    final preferences = await SharedPreferences.getInstance();
    final savedSettings = await MobilePreferences.load();
    final savedCredentialReferences =
        preferences
            .getStringList(_credentialReferencesPreferenceKey)
            ?.map((value) => value.trim())
            .where((value) => value.isNotEmpty && value.length <= 128)
            .toSet()
            .toList()
          ?..sort();
    outputController.text =
        savedSettings[_outputFolderPreferenceKey] as String? ??
        '${documents.path}/downloads';
    unawaited(refreshSettingsStorageStats());
    final savedConcurrency =
        savedSettings[_queueConcurrencyPreferenceKey] as int?;
    final savedThreadCount =
        savedSettings[_downloadThreadCountPreferenceKey] as int?;
    final savedRetryAttempts =
        savedSettings[_retryAttemptsPreferenceKey] as int?;
    final savedSpeedLimit = savedSettings[_speedLimitKbpsPreferenceKey] as int?;
    final savedSftpKnownHosts = preferences.getString(
      _sftpKnownHostsPreferenceKey,
    );
    controller.setSftpKnownHosts(savedSftpKnownHosts);
    controller.configureTotalLimit((savedSpeedLimit ?? 0).clamp(0, 1 << 53));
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
    if (_backgroundExpired || await backgroundService.pendingExpiration()) {
      await _expireBackground();
      // 作者: long。冷启动的 resumed 可能早于异步加载；保存暂停完成后若已在前台，必须解除只属于后台的调度限制。
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        _backgroundExpired = false;
      }
    }
    incomingDownloads.start(
      (item) async {
        if (!mounted) {
          incomingDownloads.deferCurrent();
          return;
        }
        final action = item['action'];
        if (action != null) {
          await operateTasks(
            controller.tasks.map((task) => task.id).toList(),
            action,
          );
          return;
        }
        if (item['error'] != null) {
          await showDialog<void>(
            context: context,
            builder: (context) => AlertDialog(
              title: const Text('导入失败'),
              content: Text(item['error']!),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('确定'),
                ),
              ],
            ),
          );
          return;
        }
        final source = item['source'];
        if (source != null) {
          if (controller.tasks.any((task) => task.source == source)) return;
          if (source.trim().contains('\n')) {
            await showBatchImport(initialText: source);
            final existing = controller.tasks
                .map((task) => task.source)
                .toSet();
            if (source
                .split('\n')
                .where((line) => line.trim().isNotEmpty)
                .any((line) => !existing.contains(line.trim()))) {
              incomingDownloads.deferCurrent();
            }
          } else {
            if (await showNewTaskDialog(initialSource: source) != true) {
              incomingDownloads.deferCurrent();
            }
          }
        }
      },
      taskSources: () => controller.tasks.map((task) => task.source),
      signalDriven: Platform.isAndroid,
      onChanged: _refresh,
    );
    _scheduleQueue();
  }

  void _updateRows(List<DownloadTask> changed) {
    if (!mounted) return;
    for (final task in changed) {
      (_rowValues[task.id] ??= ValueNotifier(task)).value = task;
    }
    // 作者: long。通知展示汇总进度，但每个网络回调都扫描历史任务并不会增加用户可见的信息。
    _progressNotification ??= Timer(const Duration(seconds: 1), () {
      _progressNotification = null;
      if (mounted) unawaited(_updateBackgroundNotification());
    });
  }

  void _refresh() {
    if (mounted) {
      if (!loading && _rowValues.isNotEmpty) {
        final running = <String>{};
        for (final task in controller.tasks) {
          if (task.state != DownloadState.running) continue;
          running.add(task.id);
          _rowValues[task.id]?.value = task;
        }
        _rowValues.removeWhere((id, value) {
          if (running.contains(id)) return false;
          value.dispose();
          return true;
        });
      }
      setState(() {});
    }
    unawaited(_updateBackgroundNotification());
    if (!loading) unawaited(incomingDownloads.cleanup());
    if (!loading) _refreshScheduledWakeup();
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
    String? hlsAudioLanguage,
    bool hlsKeepTransportStream = false,
    DateTime? scheduledAt,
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
      hlsAudioLanguage: hlsAudioLanguage,
      hlsKeepTransportStream: hlsKeepTransportStream,
      scheduledAt: scheduledAt,
    );
    setState(() {
      queueFilter = QueueFilter.all;
    });
    _scheduleQueue();
    return true;
  }

  void _scheduleQueue() {
    if (!loading) _refreshScheduledWakeup();
    if (loading || _backgroundExpired) return;
    if (!controller.tasks.any(
      (task) => task.state == DownloadState.queued && task.readyToStart,
    )) {
      return;
    }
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
          .then<void>((report) {
            if (report.started > 0) {
              unawaited(
                backgroundService.reportFinished(
                  report.finished,
                  report.failed,
                ),
              );
            }
          })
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

  Future<bool?> showNewTaskDialog({
    String initialSource = '',
    bool fromBatch = false,
  }) {
    return showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => NewTaskDialog(
        initialSource: initialSource,
        onBatchImport: fromBatch
            ? null
            : () {
                Navigator.pop(context);
                unawaited(showBatchImport());
              },
        strings: strings,
        defaultOutputFolder: outputController.text,
        onPickOutputFolder: pickOutputFolderForNewTask,
        onReadClipboard: readClipboardSource,
        onScanQr: scanQrSource,
        onLoadStorageStats: loadStorageStats,
        onInspectTorrentMetadata: inspectTorrentMetadataFromSource,
        onInspectCancellable: (source, cancellation) =>
            inspectTorrentMetadataFromSource(
              source,
              cancellation: cancellation,
            ),
        onCreate: createTask,
        credentialReferences: credentialReferences,
        onCreateWithCredential: createTask,
      ),
    );
  }

  Future<void> showIncomingDownloads() async {
    final selected = await showDialog<Map<String, String>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('待处理导入'),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: [
                if (incomingDownloads.deferred.isEmpty) const Text('没有待处理的导入'),
                for (final item in incomingDownloads.deferred)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      item['source'] ?? item['error'] ?? '',
                      style: const TextStyle(fontSize: 13),
                    ),
                    onTap: () => Navigator.pop(context, item),
                    trailing: IconButton(
                      tooltip: '舍弃导入',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () async {
                        try {
                          await incomingDownloads.discardDeferred(item);
                          if (context.mounted) setDialogState(() {});
                        } catch (_) {
                          if (context.mounted) _showSnack('未能移除导入，请稍后重试');
                        }
                      },
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('稍后处理'),
            ),
          ],
        ),
      ),
    );
    if (selected != null && mounted) {
      await incomingDownloads.processDeferred(selected);
    }
  }

  Future<void> showBatchImport({String initialText = ''}) async {
    final sources = await showDialog<List<String>>(
      context: context,
      builder: (_) => BatchImportDialog(
        initialText: initialText,
        existing: controller.tasks.map((task) => task.source).toSet(),
      ),
    );
    if (sources == null || !mounted) return;
    var created = 0;
    for (final source in sources) {
      if (!mounted) return;
      if (await showNewTaskDialog(initialSource: source, fromBatch: true) !=
          true) {
        break;
      }
      created++;
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('批量导入'),
        content: Text('已创建 $created 项，剩余 ${sources.length - created} 项未创建'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('确定'),
          ),
        ],
      ),
    );
  }

  Future<void> operateTasks(List<String> ids, String action) async {
    await controller.operateMany(ids, action);
    if (action == 'resume' || action == 'retry') _scheduleQueue();
  }

  void showMaintenance() {
    showDialog<void>(
      context: context,
      builder: (_) => MaintenanceDialog(
        controller: controller,
        settings: {
          'concurrency': queueConcurrency,
          'threads': downloadThreadCount,
          'retries': retryAttempts,
          'speedLimitKbps': speedLimitKbps,
          'theme': widget.themeMode.name,
          'language': widget.language.name,
          'outputFolder': outputController.text,
        },
        onRestoreSettings: (settings) async {
          final changes = <String, Object?>{};
          if (settings['concurrency'] is int) {
            changes[_queueConcurrencyPreferenceKey] = clampQueueConcurrency(
              settings['concurrency'] as int,
            );
          }
          if (settings['threads'] is int) {
            changes[_downloadThreadCountPreferenceKey] =
                clampDownloadThreadCount(settings['threads'] as int);
          }
          if (settings['retries'] is int) {
            changes[_retryAttemptsPreferenceKey] = clampRetryAttempts(
              settings['retries'] as int,
            );
          }
          if (settings['speedLimitKbps'] is int) {
            changes[_speedLimitKbpsPreferenceKey] =
                (settings['speedLimitKbps'] as int).clamp(0, 1 << 53);
          }
          ThemeMode? theme;
          for (final mode in ThemeMode.values) {
            if (mode.name == settings['theme']) {
              theme = mode;
              changes['fluxdown.themeMode'] = mode.name;
            }
          }
          for (final language in AppLanguage.values) {
            if (language.name == settings['language']) {
              changes['fluxdown.language'] = language.name;
            }
          }
          final folder = settings['outputFolder'];
          if (folder is String) {
            if (!p.isAbsolute(folder) || !await Directory(folder).exists()) {
              throw const FormatException('保存目录不存在或不是绝对路径');
            }
            await DownloadLocation.verifyWritable(folder);
            changes[_outputFolderPreferenceKey] = folder;
          }
          await MobilePreferences.update(changes);
          if (!mounted) return;
          setState(() {
            queueConcurrency =
                changes[_queueConcurrencyPreferenceKey] as int? ??
                queueConcurrency;
            downloadThreadCount =
                changes[_downloadThreadCountPreferenceKey] as int? ??
                downloadThreadCount;
            retryAttempts =
                changes[_retryAttemptsPreferenceKey] as int? ?? retryAttempts;
            speedLimitKbps =
                changes[_speedLimitKbpsPreferenceKey] as int? ?? speedLimitKbps;
            if (folder is String) outputController.text = folder;
          });
          controller.configureTotalLimit(speedLimitKbps);
          if (theme != null) await widget.onThemeModeChanged(theme);
          final language = AppLanguage.values
              .where((value) => value.name == settings['language'])
              .firstOrNull;
          if (language != null) widget.onLanguageChanged(language);
          unawaited(refreshSettingsStorageStats());
          // 作者: long。恢复任务保持暂停，整组设置提交后也不在恢复弹框内启动下载。
        },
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
      await MobilePreferences.update({_outputFolderPreferenceKey: normalized});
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
    await _saveSetting({_queueConcurrencyPreferenceKey: normalized}, () {
      setState(() => queueConcurrency = normalized);
      _scheduleQueue();
    });
  }

  Future<void> _saveSetting(
    Map<String, Object?> changes,
    VoidCallback apply,
  ) async {
    try {
      await MobilePreferences.update(changes);
      if (mounted) apply();
    } catch (_) {
      if (!mounted) return;
      FocusManager.instance.primaryFocus?.unfocus();
      setState(() {});
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('设置保存失败'),
          content: const Text('设置未生效，请重试。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('确定'),
            ),
          ],
        ),
      );
    }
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
    await _saveSetting({
      _downloadThreadCountPreferenceKey: normalized,
    }, () => setState(() => downloadThreadCount = normalized));
  }

  Future<void> setRetryAttempts(int value) async {
    final normalized = clampRetryAttempts(value);
    await _saveSetting({
      _retryAttemptsPreferenceKey: normalized,
    }, () => setState(() => retryAttempts = normalized));
  }

  Future<void> setSpeedLimitKbps(int value) async {
    final normalized = value.clamp(0, 1 << 53).toInt();
    await _saveSetting({_speedLimitKbpsPreferenceKey: normalized}, () {
      controller.configureTotalLimit(normalized);
      setState(() => speedLimitKbps = normalized);
    });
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
    final completed = controller.tasks
        .where((task) => task.id == id)
        .firstOrNull;
    if (completed != null &&
        (completed.state == DownloadState.finished ||
            completed.state == DownloadState.failed)) {
      await backgroundService.reportFinished(
        completed.state == DownloadState.finished ? 1 : 0,
        completed.state == DownloadState.failed ? 1 : 0,
      );
    }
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
    if (!mounted) return;
    final mode = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移除任务'),
        content: const Text('仅移除记录会保留下载文件与断点数据。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'files'),
            child: const Text('查看文件占用'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'record'),
            child: const Text('仅移除记录'),
          ),
        ],
      ),
    );
    if (mode == 'record') {
      await controller.remove(id);
      return;
    }
    if (mode != 'files' || !mounted) return;
    try {
      final preview = await controller.taskStorage(id);
      if (!mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('删除文件和任务'),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: Text(
                '共 ${preview['bytes']} 字节\n${(preview['files'] as List).map((file) => file['path']).join('\n')}',
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除以上文件'),
            ),
          ],
        ),
      );
      if (confirmed == true) {
        await controller.taskStorage(
          id,
          delete: true,
          previewToken: preview['previewToken'] as String,
        );
        await controller.remove(id);
      }
    } catch (error) {
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('未能清理'),
            content: Text('$error'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('确定'),
              ),
            ],
          ),
        );
      }
    }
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
    if (task.isTorrentLike && task.selectedTorrentFiles.length > 1) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => TorrentFolderPage(
            strings: strings,
            controller: controller,
            task: task,
            initiallySelecting: true,
          ),
        ),
      );
      return;
    }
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
        onEdit:
            task.state == DownloadState.queued ||
                task.state == DownloadState.paused ||
                task.state == DownloadState.failed
            ? () {
                Navigator.pop(context);
                unawaited(
                  showDialog<void>(
                    context: context,
                    builder: (_) => EditTaskDialog(
                      task: task,
                      onPickOutput: pickOutputFolderForNewTask,
                      onSave: (source, name, output, at) async {
                        await controller.editTask(
                          task,
                          source: source,
                          fileName: name,
                          outputFolder: output,
                          scheduledAt: at,
                        );
                        _scheduleQueue();
                      },
                    ),
                  ),
                );
              }
            : null,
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
      onLanguageChanged: (value) => _saveSetting({
        'fluxdown.language': value.name,
      }, () => widget.onLanguageChanged(value)),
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
      onMaintenance: showMaintenance,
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
                      progressFor: (task) => task.state == DownloadState.running
                          ? _rowValues.putIfAbsent(
                              task.id,
                              () => ValueNotifier(task),
                            )
                          : null,
                      incomingCount: incomingDownloads.deferred.length,
                      onIncoming: showIncomingDownloads,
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
                      onBatchAction: operateTasks,
                    ),
                    settingsView,
                  ],
                ),
        ),
        floatingActionButton: loading || currentTab != MobileHomeTab.tasks
            ? null
            : FloatingActionButton(
                key: const ValueKey('new-task-fab'),
                onPressed: () => showNewTaskDialog(),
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
