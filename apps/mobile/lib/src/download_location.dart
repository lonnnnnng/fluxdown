import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';

class DownloadLocation {
  static const _channel = MethodChannel('dev.fluxdown.mobile/storage');

  static Future<String?> pick(String title) async {
    final selected = Platform.isIOS
        ? await _channel.invokeMethod<String>('pickOutputDirectory')
        : await FilePicker.getDirectoryPath(dialogTitle: title);
    if (selected == null || selected.trim().isEmpty) return null;
    final path = selected.trim();
    try {
      await verifyWritable(path);
    } on FileSystemException {
      if (!Platform.isAndroid ||
          await _channel.invokeMethod<bool>('requestStorageAccess') != true) {
        rethrow;
      }
      await verifyWritable(path);
    }
    return path;
  }

  static Future<void> restoreAccess() async {
    if (Platform.isIOS) {
      await _channel.invokeMethod<void>('restoreOutputDirectories');
    }
  }

  static Future<void> verifyWritable(String path) async {
    // 作者: long。系统选择器返回路径不代表下载引擎可写；确认创建、落盘和删除后才能替换用户原设置。
    final directory = Directory(path);
    await directory.create(recursive: true);
    final probe = await directory.createTemp('.fluxdown-access-');
    try {
      await File('${probe.path}/probe').writeAsString('FluxDown', flush: true);
    } finally {
      await probe.delete(recursive: true);
    }
  }
}
