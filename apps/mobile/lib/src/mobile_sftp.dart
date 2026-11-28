import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';

import 'mobile_credential_store.dart';
import 'mobile_sftp_host_key.dart';
import 'connection_guard.dart';

class SftpTransferSpec {
  const SftpTransferSpec({
    required this.host,
    required this.port,
    required this.username,
    required this.password,
    required this.remotePath,
    required this.fileName,
  });

  factory SftpTransferSpec.fromUri(Uri uri, {String? fileName}) {
    if (uri.scheme != 'sftp' || uri.host.isEmpty || uri.pathSegments.isEmpty) {
      throw FormatException('Invalid SFTP URL: $uri');
    }
    if (uri.userInfo.isEmpty) {
      throw FormatException('SFTP URL must include a username: $uri');
    }

    final parts = uri.userInfo.split(':');
    final username = Uri.decodeComponent(parts.first);
    final password = parts.length > 1
        ? Uri.decodeComponent(parts.skip(1).join(':'))
        : '';
    final segment = uri.pathSegments
        .where((part) => part.trim().isNotEmpty)
        .last;

    return SftpTransferSpec(
      host: uri.host,
      port: uri.hasPort ? uri.port : 22,
      username: username,
      password: password,
      remotePath: uri.pathSegments.map(Uri.decodeComponent).join('/'),
      fileName: fileName?.trim().isNotEmpty == true
          ? fileName!.trim()
          : Uri.decodeComponent(segment),
    );
  }

  final String host;
  final int port;
  final String username;
  final String password;
  final String remotePath;
  final String fileName;
}

class MobileSftpClient {
  MobileSftpClient._(this._client, this._sftp, this._guard);

  final SSHClient _client;
  final SftpClient _sftp;
  final ConnectionGuard _guard;

  static Future<MobileSftpClient> connect(
    SftpTransferSpec spec, {
    String? knownHosts,
    MobileCredential? credential,
    bool Function()? isCancelled,
  }) async {
    final hostPolicy = knownHosts?.trim().isNotEmpty == true
        ? MobileSftpKnownHosts.parse(knownHosts!)
        : null;
    List<SSHKeyPair>? identities;
    if (credential?.usesPrivateKey == true) {
      try {
        // 作者: long
        // 私钥只在建立本次 SSH 会话前从安全存储解密到内存，dartssh2 负责解析
        // OpenSSH/RSA/EC PEM；解析失败统一转成不泄露私钥内容的可操作错误。
        identities = SSHKeyPair.fromPem(
          credential!.privateKeyPem!,
          credential.passphrase,
        );
      } on Object {
        throw const FormatException('SFTP 私钥无法解析或口令错误');
      }
    }
    final guard = ConnectionGuard(isCancelled ?? () => false);
    try {
      final socket = await guard.wait(
        SSHSocket.connect(
          spec.host,
          spec.port,
          timeout: const Duration(seconds: 20),
        ),
        disposeLate: (socket) => socket.close(),
      );
      guard.own(socket.close);
      final client = SSHClient(
        socket,
        username: spec.username,
        identities: identities,
        onVerifyHostKey: hostPolicy == null
            ? null
            : (type, fingerprint) => hostPolicy.verify(
                host: spec.host,
                port: spec.port,
                keyType: type,
                fingerprint: fingerprint,
              ),
        onPasswordRequest: credential?.usesPrivateKey == true
            ? null
            : () => spec.password,
      );
      guard.own(client.close);
      final sftp = await guard.wait(client.sftp());
      return MobileSftpClient._(client, sftp, guard);
    } catch (_) {
      guard.close();
      rethrow;
    }
  }

  Future<int?> size(String remotePath) async {
    return (await _guard.wait(_sftp.stat(remotePath))).size;
  }

  Future<int> download({
    required String remotePath,
    required IOSink sink,
    required int startingBytes,
    required bool Function() isCancelled,
    FutureOr<void> Function(int byteCount)? throttleBytes,
    required FutureOr<void> Function(int downloadedBytes) onProgress,
  }) async {
    var downloaded = startingBytes;
    final file = await _guard.wait(
      _sftp.open(remotePath, mode: SftpFileOpenMode.read),
    );
    try {
      await for (final chunk
          in file
              .read(offset: startingBytes)
              .timeout(
                const Duration(seconds: 30),
                onTimeout: (sink) {
                  _guard.close();
                  sink.addError(TimeoutException('SFTP 数据等待超时'));
                  sink.close();
                },
              )) {
        if (isCancelled()) {
          throw const SftpDownloadCancelled();
        }
        await throttleBytes?.call(chunk.length);
        if (isCancelled()) {
          throw const SftpDownloadCancelled();
        }
        sink.add(chunk);
        downloaded += chunk.length;
        await onProgress(downloaded);
      }
      return downloaded;
    } finally {
      try {
        await _guard.wait(file.close());
      } on Object {
        /* 作者: long。连接取消后句柄已失效，不再等待关闭应答。 */
      }
    }
  }

  Future<void> close() async {
    _guard.close();
    await _client.done.timeout(const Duration(seconds: 2)).catchError((_) {});
  }
}

class SftpDownloadCancelled implements Exception {
  const SftpDownloadCancelled();
}
