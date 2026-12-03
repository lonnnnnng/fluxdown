import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/main.dart';
import 'package:fluxdown_mobile/src/app_theme.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/mobile_torrent.dart';
import 'package:fluxdown_mobile/src/transfer_metrics.dart';

void main() {
  testWidgets('failed task submission stays editable and can close', (
    tester,
  ) async {
    var attempts = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => NewTaskDialog(
                  strings: AppStrings.zh,
                  defaultOutputFolder: '/downloads',
                  onPickOutputFolder: () async => null,
                  onReadClipboard: () async => null,
                  onScanQr: () async => null,
                  onLoadStorageStats: (_) async => null,
                  onInspectTorrentMetadata: (_) async => null,
                  onCreate:
                      ({
                        required source,
                        required outputFolder,
                        fileName,
                        torrentName,
                        torrentFiles = const [],
                        selectedTorrentFileIndexes,
                        expectedSha256,
                        hlsVariantIndex,
                        hlsAudioLanguage,
                        hlsKeepTransportStream = false,
                        scheduledAt,
                      }) async {
                        attempts++;
                        throw StateError(
                          'private vault internals must not appear',
                        );
                      },
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('new-task-source')),
      'https://example.test/a.zip',
    );
    await tester.tap(find.byKey(const ValueKey('new-task-submit')));
    await tester.pumpAndSettle();
    expect(find.text('无法保存下载任务，请检查存储空间和凭据后重试。'), findsOneWidget);
    expect(find.textContaining('private vault'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('new-task-submit')));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    await tester.tap(find.byKey(const ValueKey('new-task-close')));
    await tester.pumpAndSettle();
    expect(find.byType(NewTaskDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('long handoff status wraps inside a narrow task card', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final task =
        DownloadTask.create(
          source:
              'ed2k://|file|example.bin|10|01234567890123456789012345678901234567|/',
          outputFolder: '/downloads',
        ).copyWith(
          state: DownloadState.handedOff,
          handoffBackend: 'android-external-app',
          handedOffAt: DateTime(2026, 11, 28),
        );
    await tester.pumpWidget(
      MaterialApp(
        theme: fluxDownTheme(Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(1.4)),
          child: child!,
        ),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: DownloadTaskCard(
              strings: AppStrings.en,
              task: task,
              onToggle: () {},
              onStart: () {},
              onPause: () {},
              onRemove: () {},
              onCopySource: () {},
              onShowProperties: () {},
              onOpenDetails: () {},
              onOpenFile: () {},
              onShareFile: () {},
              onRedownload: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'closing metadata preparation ignores late results without enqueue',
    (tester) async {
      final metadata = Completer<TorrentMetadata?>();
      var creates = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => NewTaskDialog(
                    strings: AppStrings.zh,
                    defaultOutputFolder: '/downloads',
                    onPickOutputFolder: () async => null,
                    onReadClipboard: () async => null,
                    onScanQr: () async => null,
                    onLoadStorageStats: (_) async => null,
                    onInspectTorrentMetadata: (_) => metadata.future,
                    onCreate:
                        ({
                          required source,
                          required outputFolder,
                          fileName,
                          torrentName,
                          torrentFiles = const [],
                          selectedTorrentFileIndexes,
                          expectedSha256,
                          hlsVariantIndex,
                          hlsAudioLanguage,
                          hlsKeepTransportStream = false,
                          scheduledAt,
                        }) async {
                          creates++;
                          return true;
                        },
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('new-task-source')),
        'magnet:?xt=urn:btih:0123456789012345678901234567890123456789',
      );
      await tester.tap(find.byKey(const ValueKey('new-task-submit')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('new-task-close')));
      await tester.pumpAndSettle();
      metadata.complete(null);
      await tester.pumpAndSettle();
      expect(creates, 0);
      expect(find.byType(NewTaskDialog), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
  for (final brightness in Brightness.values) {
    testWidgets(
      'narrow new task supports keyboard and large text in $brightness',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            theme: fluxDownTheme(brightness),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.3),
                viewInsets: const EdgeInsets.only(bottom: 280),
              ),
              child: child!,
            ),
            home: Scaffold(
              body: NewTaskDialog(
                strings: AppStrings.zh,
                defaultOutputFolder: '/downloads',
                onPickOutputFolder: () async => null,
                onReadClipboard: () async => null,
                onScanQr: () async => null,
                onLoadStorageStats: (_) async => null,
                onInspectTorrentMetadata: (_) async => null,
                onCreate: _acceptTask,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final submit = find.byKey(const ValueKey('new-task-submit'));
        expect(tester.getBottomRight(submit).dy, lessThan(520));
        await tester.tap(submit);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text(AppStrings.zh.sourceRequired), findsOneWidget);
      },
    );
  }
  testWidgets('floating navigation centers content above the safe area', (
    tester,
  ) async {
    var selectedIndex = 0;

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(padding: const EdgeInsets.only(bottom: 24)),
          child: child!,
        ),
        home: StatefulBuilder(
          builder: (context, setState) => Scaffold(
            bottomNavigationBar: CompactHomeNavigationBar(
              selectedIndex: selectedIndex,
              onDestinationSelected: (index) {
                setState(() => selectedIndex = index);
              },
              destinations: const [
                CompactHomeNavigationDestination(
                  icon: Icons.download_outlined,
                  selectedIcon: Icons.download,
                  label: '任务',
                ),
                CompactHomeNavigationDestination(
                  icon: Icons.settings_outlined,
                  selectedIcon: Icons.settings,
                  label: '设置',
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final bar = find.byKey(const ValueKey('compact-home-navigation-bar'));
    expect(tester.getSize(bar).height, 60);
    expect(tester.getBottomRight(bar).dy, lessThanOrEqualTo(600 - 24));

    final barCenter = tester.getCenter(bar).dy;
    final taskContent = find.byKey(
      const ValueKey('compact-home-navigation-content-任务'),
    );
    final indicator = find.byKey(
      const ValueKey('compact-home-navigation-indicator-任务'),
    );
    final label = find.byKey(
      const ValueKey('compact-home-navigation-label-任务'),
    );
    expect(tester.getCenter(taskContent).dy, barCenter);
    expect(tester.getRect(indicator).contains(tester.getCenter(label)), isTrue);
    expect(
      tester
          .getRect(indicator)
          .contains(tester.getCenter(find.byIcon(Icons.download))),
      isTrue,
    );
    final primary = Theme.of(tester.element(label)).colorScheme.primary;
    expect(tester.widget<Text>(label).style?.color, primary);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey('compact-home-navigation-label-设置')),
          )
          .style
          ?.color,
      Theme.of(tester.element(label)).colorScheme.onSurfaceVariant,
    );
    final taskInkWell = tester.widget<InkWell>(
      find.byKey(const ValueKey('compact-home-navigation-item-任务')),
    );
    expect(taskInkWell.splashFactory, NoSplash.splashFactory);
    expect(
      taskInkWell.overlayColor?.resolve({WidgetState.pressed}),
      Colors.transparent,
    );
    expect(tester.widget<SizedBox>(indicator).child, isA<Center>());

    await tester.tap(
      find.byKey(const ValueKey('compact-home-navigation-item-设置')),
    );
    await tester.pumpAndSettle();
    expect(selectedIndex, 1);
    expect(find.byIcon(Icons.settings), findsOneWidget);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey('compact-home-navigation-label-设置')),
          )
          .style
          ?.color,
      primary,
    );
    expect(
      tester.widget<Text>(label).style?.color,
      Theme.of(tester.element(label)).colorScheme.onSurfaceVariant,
    );
  });

  testWidgets('new task dialog fills clipboard and QR sources', (tester) async {
    final storagePaths = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NewTaskDialog(
            strings: AppStrings.zh,
            defaultOutputFolder: '/downloads',
            onPickOutputFolder: () async => '/picked',
            onReadClipboard: () async =>
                'https://example.com/files/archive.zip',
            onScanQr: () async => 'https://example.com/video/index.m3u8',
            onLoadStorageStats: (path) async {
              storagePaths.add(path);
              return const StorageStats(totalBytes: 1000, freeBytes: 400);
            },
            onInspectTorrentMetadata: (_) async => null,
            onCreate: _acceptTask,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('new-task-paste')), findsOneWidget);
    expect(find.byKey(const ValueKey('new-task-scan')), findsOneWidget);
    expect(find.byKey(const ValueKey('storage-stats')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('new-task-paste')));
    await tester.pumpAndSettle();
    expect(_text(tester, 'new-task-source'), contains('archive.zip'));
    expect(_text(tester, 'new-task-file-name'), 'archive.zip');

    await tester.tap(find.byKey(const ValueKey('new-task-scan')));
    await tester.pumpAndSettle();
    expect(_text(tester, 'new-task-source'), contains('index.m3u8'));
    expect(_text(tester, 'new-task-file-name'), 'index.mp4');
    expect(find.byKey(const ValueKey('new-task-hls-variant')), findsOneWidget);
    expect(find.byKey(const ValueKey('new-task-hls-keep-ts')), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('new-task-hls-variant')),
      '1',
    );
    expect(_text(tester, 'new-task-hls-variant'), '1');

    await tester.tap(find.byKey(const ValueKey('new-task-pick-folder')));
    await tester.pumpAndSettle();
    expect(_text(tester, 'new-task-output-folder'), '/picked');
    expect(storagePaths, ['/downloads', '/picked']);
  });

  testWidgets('new task rejects unknown and oversized sources before enqueue', (
    tester,
  ) async {
    var createCount = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NewTaskDialog(
            strings: AppStrings.zh,
            defaultOutputFolder: '/downloads',
            onPickOutputFolder: () async => null,
            onReadClipboard: () async => null,
            onScanQr: () async => null,
            onLoadStorageStats: (_) async => null,
            onInspectTorrentMetadata: (_) async => null,
            onCreate:
                ({
                  required source,
                  required outputFolder,
                  fileName,
                  torrentName,
                  torrentFiles = const [],
                  selectedTorrentFileIndexes,
                  expectedSha256,
                  hlsVariantIndex,
                  hlsAudioLanguage,
                  hlsKeepTransportStream = false,
                  scheduledAt,
                }) async {
                  createCount += 1;
                  return true;
                },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('new-task-source')),
      'mailto:someone@example.com',
    );
    await tester.tap(find.byKey(const ValueKey('new-task-submit')));
    await tester.pumpAndSettle();
    expect(find.text(AppStrings.zh.sourceUnsupported), findsOneWidget);
    expect(createCount, 0);

    await tester.enterText(
      find.byKey(const ValueKey('new-task-source')),
      'https://example.com/${List.filled(8190, 'x').join()}',
    );
    await tester.tap(find.byKey(const ValueKey('new-task-submit')));
    await tester.pumpAndSettle();
    expect(find.text(AppStrings.zh.sourceTooLong), findsOneWidget);
    expect(createCount, 0);
  });

  testWidgets('settings submits values without a protocol details entry', (
    tester,
  ) async {
    int? concurrency;
    int? threads;
    int? retries;
    int? speed;
    ThemeMode? themeMode;
    final output = TextEditingController(text: '/downloads');
    addTearDown(output.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsView(
            strings: AppStrings.zh,
            language: AppLanguage.zh,
            queueConcurrency: 1,
            downloadThreadCount: 8,
            retryAttempts: 1,
            speedLimitKbps: 0,
            outputFolderListenable: output,
            onLanguageChanged: (_) {},
            onThemeModeChanged: (value) => themeMode = value,
            onConcurrencyChanged: (value) => concurrency = value,
            onDownloadThreadCountChanged: (value) => threads = value,
            onRetryAttemptsChanged: (value) => retries = value,
            onSpeedLimitChanged: (value) => speed = value,
            onPickOutputFolder: () {},
            storageStats: const StorageStats(totalBytes: 1000, freeBytes: 400),
            storageLoading: false,
            storageUnavailable: false,
          ),
        ),
      ),
    );

    final themeMenu = find.byKey(const ValueKey('settings-theme-mode'));
    for (final mode in [ThemeMode.dark, ThemeMode.light, ThemeMode.system]) {
      await tester.tap(themeMenu);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CheckedPopupMenuItem<ThemeMode>>(
              find.byKey(const ValueKey('settings-theme-system')),
            )
            .checked,
        isTrue,
      );
      await tester.tap(find.byKey(ValueKey('settings-theme-${mode.name}')));
      await tester.pumpAndSettle();
      expect(themeMode, mode);
    }
    await tester.ensureVisible(
      find.byKey(const ValueKey('settings-speed-limit')),
    );
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(4));
    await tester.enterText(fields.at(0), '3');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.enterText(fields.at(1), '12');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.enterText(fields.at(2), '2');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.enterText(fields.at(3), '1.5');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();

    expect(concurrency, 3);
    expect(threads, 12);
    expect(retries, 2);
    expect(speed, 1536);
    expect(find.text('协议能力'), findsNothing);
    final settingsTitle = find.byKey(const ValueKey('settings-page-title'));
    expect(tester.widget<Text>(settingsTitle).style?.fontSize, 24);
    final titlePosition = tester.getTopLeft(settingsTitle);
    await tester.drag(
      find.byKey(const ValueKey('settings-content-scroll')),
      const Offset(0, -800),
    );
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(settingsTitle), titlePosition);
    final scrollable = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byKey(const ValueKey('settings-content-scroll')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    expect(scrollable.position.pixels, greaterThan(0));
    await tester.drag(find.byType(ListView).first, const Offset(0, 800));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(settingsTitle).dy, 20);
  });

  testWidgets('settings exposes secure credential references', (tester) async {
    var added = 0;
    String? deleted;
    final output = TextEditingController(text: '/downloads');
    addTearDown(output.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsView(
            strings: AppStrings.zh,
            language: AppLanguage.zh,
            queueConcurrency: 1,
            downloadThreadCount: 8,
            retryAttempts: 1,
            speedLimitKbps: 0,
            outputFolderListenable: output,
            credentialReferences: const ['office-sftp'],
            onAddCredential: () => added += 1,
            onDeleteCredential: (value) => deleted = value,
            onLanguageChanged: (_) {},
            onConcurrencyChanged: (_) {},
            onDownloadThreadCountChanged: (_) {},
            onRetryAttemptsChanged: (_) {},
            onSpeedLimitChanged: (_) {},
            onPickOutputFolder: () {},
            storageStats: const StorageStats(totalBytes: 1000, freeBytes: 400),
            storageLoading: false,
            storageUnavailable: false,
          ),
        ),
      ),
    );

    await tester.drag(find.byType(ListView).first, const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(find.text('安全凭据'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('settings-credential-office-sftp')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('settings-add-credential')));
    await tester.tap(
      find.byKey(const ValueKey('settings-delete-credential-office-sftp')),
    );
    expect(added, 1);
    expect(deleted, 'office-sftp');
  });

  testWidgets(
    'settings exposes mobile SFTP host key import and clear actions',
    (tester) async {
      var picked = 0;
      var cleared = 0;
      final output = TextEditingController(text: '/downloads');
      addTearDown(output.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsView(
              strings: AppStrings.zh,
              language: AppLanguage.zh,
              queueConcurrency: 1,
              downloadThreadCount: 8,
              retryAttempts: 1,
              speedLimitKbps: 0,
              outputFolderListenable: output,
              sftpKnownHostsConfigured: true,
              onPickSftpKnownHosts: () => picked += 1,
              onClearSftpKnownHosts: () => cleared += 1,
              onLanguageChanged: (_) {},
              onConcurrencyChanged: (_) {},
              onDownloadThreadCountChanged: (_) {},
              onRetryAttemptsChanged: (_) {},
              onSpeedLimitChanged: (_) {},
              onPickOutputFolder: () {},
              storageStats: const StorageStats(
                totalBytes: 1000,
                freeBytes: 400,
              ),
              storageLoading: false,
              storageUnavailable: false,
            ),
          ),
        ),
      );

      await tester.drag(find.byType(ListView).first, const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(find.text('SFTP 主机密钥'), findsOneWidget);
      expect(find.text('已配置主机密钥'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('settings-import-known-hosts')),
      );
      await tester.tap(
        find.byKey(const ValueKey('settings-clear-known-hosts')),
      );
      expect(picked, 1);
      expect(cleared, 1);
    },
  );

  testWidgets(
    'new task passes selected credential reference without password',
    (tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      String? credentialReference;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: NewTaskDialog(
              strings: AppStrings.zh,
              defaultOutputFolder: '/downloads',
              credentialReferences: const ['office-http'],
              onPickOutputFolder: () async => null,
              onReadClipboard: () async => null,
              onScanQr: () async => null,
              onLoadStorageStats: (_) async =>
                  const StorageStats(totalBytes: 1000, freeBytes: 400),
              onInspectTorrentMetadata: (_) async => null,
              onCreate: _acceptTask,
              onCreateWithCredential:
                  ({
                    required source,
                    required outputFolder,
                    fileName,
                    torrentName,
                    torrentFiles = const [],
                    selectedTorrentFileIndexes,
                    expectedSha256,
                    credentialRef,
                    hlsVariantIndex,
                    hlsAudioLanguage,
                    hlsKeepTransportStream = false,
                    scheduledAt,
                  }) async {
                    credentialReference = credentialRef;
                    return true;
                  },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('new-task-source')),
        'https://example.com/private.bin',
      );
      await tester.tap(find.byKey(const ValueKey('new-task-advanced')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('new-task-credential-reference')),
      );
      await tester.tap(
        find.byKey(const ValueKey('new-task-credential-reference')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('office-http').last);
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -500),
        warnIfMissed: false,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('new-task-submit')));
      await tester.pumpAndSettle();

      expect(credentialReference, 'office-http');
    },
  );

  testWidgets('credential editor validates and returns draft', (tester) async {
    MobileCredentialDraft? draft;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => FilledButton(
              onPressed: () async {
                draft = await showDialog<MobileCredentialDraft>(
                  context: context,
                  builder: (_) =>
                      MobileCredentialEditorDialog(strings: AppStrings.zh),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('credential-reference')),
      'office-http',
    );
    await tester.enterText(
      find.byKey(const ValueKey('credential-username')),
      'alice',
    );
    await tester.enterText(
      find.byKey(const ValueKey('credential-password')),
      'secret',
    );
    await tester.tap(find.byKey(const ValueKey('credential-save')));
    await tester.pumpAndSettle();

    expect(draft?.reference, 'office-http');
    expect(draft?.username, 'alice');
    expect(draft?.password, 'secret');
  });

  testWidgets(
    'credential editor captures an SFTP private key without exposing it',
    (tester) async {
      MobileCredentialDraft? draft;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => FilledButton(
                onPressed: () async {
                  draft = await showDialog<MobileCredentialDraft>(
                    context: context,
                    builder: (_) =>
                        MobileCredentialEditorDialog(strings: AppStrings.zh),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('credential-reference')),
        'office-sftp-key',
      );
      await tester.enterText(
        find.byKey(const ValueKey('credential-username')),
        'alice',
      );
      await tester.tap(find.byKey(const ValueKey('credential-auth-type')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('SFTP 私钥').last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('credential-private-key')),
        '-----BEGIN OPENSSH PRIVATE KEY-----\nkey\n-----END OPENSSH PRIVATE KEY-----',
      );
      await tester.enterText(
        find.byKey(const ValueKey('credential-passphrase')),
        'secret-passphrase',
      );
      await tester.tap(find.byKey(const ValueKey('credential-save')));
      await tester.pumpAndSettle();

      expect(draft?.reference, 'office-sftp-key');
      expect(draft?.username, 'alice');
      expect(draft?.privateKeyPem, contains('BEGIN OPENSSH PRIVATE KEY'));
      expect(draft?.passphrase, 'secret-passphrase');
      expect(draft?.password, isEmpty);
    },
  );

  testWidgets('queue page title uses compact spacing', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: QueueView(
            strings: AppStrings.zh,
            tasks: const [],
            filter: QueueFilter.all,
            onFilterChanged: (_) {},
            onStartTask: (_) {},
            onPauseTask: (_) {},
            onRemoveTask: (_) {},
            onCopySource: (_) {},
            onShowProperties: (_) {},
            onOpenTaskDetails: (_) {},
            onOpenFile: (_) {},
            onShareFile: (_) {},
            onRedownloadTask: (_) {},
          ),
        ),
      ),
    );

    final title = find.byKey(const ValueKey('queue-page-title'));
    final tabs = find.byType(QueueFilterTabs);
    expect(tester.widget<Text>(title).style?.fontSize, 24);
    expect(tester.getTopLeft(title).dy, 20);
    final search = find.byKey(const ValueKey('queue-search'));
    expect(tester.getTopLeft(search).dy - tester.getBottomLeft(title).dy, 10);
    expect(
      tester.getTopLeft(tabs).dy - tester.getBottomLeft(search).dy,
      inInclusiveRange(10, 20),
    );
  });

  testWidgets('progress updates only the observed running row', (tester) async {
    final task = DownloadTask.create(
      source: 'https://example.test/movie',
      outputFolder: '/downloads',
    ).copyWith(state: DownloadState.running);
    final progress = ValueNotifier(task);
    var lookups = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: QueueView(
            strings: AppStrings.zh,
            tasks: [task],
            filter: QueueFilter.all,
            progressFor: (_) {
              lookups++;
              return progress;
            },
            onFilterChanged: (_) {},
            onStartTask: (_) {},
            onPauseTask: (_) {},
            onRemoveTask: (_) {},
            onCopySource: (_) {},
            onShowProperties: (_) {},
            onOpenTaskDetails: (_) {},
            onOpenFile: (_) {},
            onShareFile: (_) {},
            onRedownloadTask: (_) {},
          ),
        ),
      ),
    );
    final before = lookups;
    progress.value = task.copyWith(downloadedBytes: 2048, totalBytes: 4096);
    await tester.pump();
    expect(
      tester
          .widget<DownloadTaskCard>(find.byType(DownloadTaskCard))
          .task
          .downloadedBytes,
      2048,
    );
    expect(lookups, before);
    await tester.pumpWidget(const SizedBox.shrink());
    progress.dispose();
  });

  testWidgets('task card toggles on tap and opens actions on long press', (
    tester,
  ) async {
    var toggles = 0;
    var shares = 0;
    var properties = 0;
    final task = DownloadTask.create(
      source: 'https://example.com/file.bin',
      outputFolder: '/downloads',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DownloadTaskCard(
            strings: AppStrings.zh,
            task: task,
            onToggle: () => toggles += 1,
            onStart: () {},
            onPause: () {},
            onRemove: () {},
            onCopySource: () {},
            onShowProperties: () => properties++,
            onOpenDetails: () {},
            onOpenFile: () {},
            onShareFile: () => shares++,
            onRedownload: () {},
          ),
        ),
      ),
    );

    await tester.tap(find.byType(DownloadTaskCard));
    expect(toggles, 1);
    await tester.longPress(find.byType(DownloadTaskCard));
    await tester.pumpAndSettle();
    expect(find.text(AppStrings.zh.copyDownloadLink), findsOneWidget);
    await tester.tap(find.text(AppStrings.zh.shareFile));
    await tester.pumpAndSettle();
    expect(shares, 1);
    await tester.longPress(find.byType(DownloadTaskCard));
    await tester.pumpAndSettle();
    await tester.tap(find.text(AppStrings.zh.properties));
    await tester.pumpAndSettle();
    expect(properties, 1);
  });

  testWidgets('queue tabs group unfinished and ended task states', (
    tester,
  ) async {
    final tasks = <DownloadTask>[
      DownloadTask.create(
        source: 'https://example.com/running.bin',
        outputFolder: '/downloads',
      ).copyWith(state: DownloadState.running),
      DownloadTask.create(
        source: 'https://example.com/queued.bin',
        outputFolder: '/downloads',
      ),
      DownloadTask.create(
        source: 'https://example.com/paused.bin',
        outputFolder: '/downloads',
      ).copyWith(state: DownloadState.paused),
      DownloadTask.create(
        source: 'https://example.com/finished.bin',
        outputFolder: '/downloads',
      ).copyWith(state: DownloadState.finished),
      DownloadTask.create(
        source: 'https://example.com/handed-off.bin',
        outputFolder: '/downloads',
      ).copyWith(state: DownloadState.handedOff),
      DownloadTask.create(
        source: 'https://example.com/failed.bin',
        outputFolder: '/downloads',
      ).copyWith(state: DownloadState.failed),
    ];
    QueueFilter? selected;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: QueueFilterTabs(
            strings: AppStrings.zh,
            tasks: tasks,
            selected: QueueFilter.all,
            onSelected: (value) => selected = value,
          ),
        ),
      ),
    );

    expect(find.text('全部(6)'), findsOneWidget);
    expect(find.text('未完成(3)'), findsOneWidget);
    expect(find.text('已结束(2)'), findsOneWidget);
    expect(find.text('失败(1)'), findsOneWidget);

    await tester.tap(find.text('未完成(3)'));
    expect(selected, QueueFilter.unfinished);
  });

  testWidgets('task card shows indicators that match task state', (
    tester,
  ) async {
    final startedAt = DateTime.utc(2026, 9, 11, 8, 0, 0);
    final finishedAt = DateTime.utc(2026, 9, 11, 8, 0, 5);
    final running =
        DownloadTask.create(
          source: 'https://example.com/running.bin',
          outputFolder: '/downloads',
        ).copyWith(
          state: DownloadState.running,
          startedAt: startedAt,
          downloadedBytes: 1024,
          totalBytes: 2048,
          currentSpeedBytesPerSecond: 512,
        );
    final finished =
        DownloadTask.create(
          source: 'https://example.com/finished.bin',
          outputFolder: '/downloads',
        ).copyWith(
          state: DownloadState.finished,
          startedAt: startedAt,
          finishedAt: finishedAt,
          downloadedBytes: 2048,
          totalBytes: 2048,
          currentSpeedBytesPerSecond: 512,
        );
    final queued = DownloadTask.create(
      source: 'https://example.com/queued.bin',
      outputFolder: '/downloads',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                DownloadTaskCard(
                  strings: AppStrings.zh,
                  task: running,
                  onToggle: () {},
                  onStart: () {},
                  onPause: () {},
                  onRemove: () {},
                  onCopySource: () {},
                  onShowProperties: () {},
                  onOpenDetails: () {},
                  onOpenFile: () {},
                  onShareFile: () {},
                  onRedownload: () {},
                ),
                DownloadTaskCard(
                  strings: AppStrings.zh,
                  task: finished,
                  onToggle: () {},
                  onStart: () {},
                  onPause: () {},
                  onRemove: () {},
                  onCopySource: () {},
                  onShowProperties: () {},
                  onOpenDetails: () {},
                  onOpenFile: () {},
                  onShareFile: () {},
                  onRedownload: () {},
                ),
                DownloadTaskCard(
                  strings: AppStrings.zh,
                  task: queued,
                  onToggle: () {},
                  onStart: () {},
                  onPause: () {},
                  onRemove: () {},
                  onCopySource: () {},
                  onShowProperties: () {},
                  onOpenDetails: () {},
                  onOpenFile: () {},
                  onShareFile: () {},
                  onRedownload: () {},
                ),
              ],
            ),
          ),
        ),
      ),
    );

    expect(
      find.byKey(ValueKey('task-live-speed-${running.id}')),
      findsOneWidget,
    );
    expect(
      find.byKey(ValueKey('task-live-speed-${finished.id}')),
      findsNothing,
    );
    expect(
      find.byKey(ValueKey('task-state-indicator-${finished.id}')),
      findsOneWidget,
    );
    expect(
      find.byKey(ValueKey('task-state-indicator-${queued.id}')),
      findsOneWidget,
    );
    expect(find.text(AppStrings.zh.waitingStart), findsOneWidget);
  });

  testWidgets(
    'torrent selection nearly fills the screen and shows complete file details',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const longName = '这是一个需要完整显示而不能用省略号截断的超长测试视频文件名称.mp4';
      final files = <TorrentFileEntry>[
        const TorrentFileEntry(
          index: 0,
          path: '动画/第一季/$longName',
          name: longName,
          size: 1024 * 1024,
        ),
        ...List.generate(
          24,
          (index) => TorrentFileEntry(
            index: index + 1,
            path: '动画/第一季/第${index + 2}集.mkv',
            name: '第${index + 2}集.mkv',
            size: (index + 2) * 1024,
          ),
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showTorrentFileSelectionDialog(
                  context,
                  strings: AppStrings.zh,
                  metadata: TorrentMetadata(name: '动画', files: files),
                ),
                child: const Text('选择文件'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('选择文件'));
      await tester.pumpAndSettle();

      final dialogSize = tester.getSize(
        find.byKey(const ValueKey('torrent-file-selection-dialog')),
      );
      expect(dialogSize.width, greaterThan(390 * 0.9));
      expect(dialogSize.height, greaterThan(844 * 0.9));

      final fileName = tester.widget<Text>(
        find.byKey(const ValueKey('torrent-file-name-0')),
      );
      expect(fileName.data, longName);
      expect(fileName.maxLines, isNull);
      expect(fileName.overflow, TextOverflow.visible);
      expect(find.text('文件格式: MP4'), findsOneWidget);
      expect(find.text('文件大小: 1.0 MB'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('torrent-file-selection-confirm')),
        findsOneWidget,
      );

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('torrent-file-24')),
        500,
        scrollable: find.descendant(
          of: find.byKey(const ValueKey('torrent-file-list')),
          matching: find.byType(Scrollable),
        ),
      );
      expect(find.text('第25集.mkv'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('torrent-file-selection-confirm')),
        findsOneWidget,
      );
    },
  );

  testWidgets('magnet task is created only after file selection is confirmed', (
    tester,
  ) async {
    var createCount = 0;
    List<int>? createdSelection;
    const metadata = TorrentMetadata(
      name: '完整的动画资源目录',
      files: [
        TorrentFileEntry(
          index: 0,
          path: '完整的动画资源目录/第一集.mp4',
          name: '第一集.mp4',
          size: 1024,
        ),
        TorrentFileEntry(
          index: 1,
          path: '完整的动画资源目录/第二集.mkv',
          name: '第二集.mkv',
          size: 2048,
        ),
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NewTaskDialog(
            strings: AppStrings.zh,
            defaultOutputFolder: '/downloads',
            onPickOutputFolder: () async => null,
            onReadClipboard: () async => null,
            onScanQr: () async => null,
            onLoadStorageStats: (_) async =>
                const StorageStats(totalBytes: 1000, freeBytes: 400),
            onInspectTorrentMetadata: (_) async => metadata,
            onCreate:
                ({
                  required source,
                  required outputFolder,
                  fileName,
                  torrentName,
                  torrentFiles = const [],
                  selectedTorrentFileIndexes,
                  expectedSha256,
                  hlsVariantIndex,
                  hlsAudioLanguage,
                  hlsKeepTransportStream = false,
                  scheduledAt,
                }) async {
                  createCount += 1;
                  createdSelection = selectedTorrentFileIndexes;
                  return true;
                },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('new-task-source')),
      'magnet:?xt=urn:btih:0123456789abcdef',
    );

    await tester.tap(find.byKey(const ValueKey('new-task-submit')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.byKey(const ValueKey('torrent-file-selection-dialog')),
      findsOneWidget,
    );

    await tester.tap(find.text(AppStrings.zh.close));
    await tester.pumpAndSettle();
    expect(createCount, 0);
    expect(find.byType(NewTaskDialog), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('new-task-submit')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(
      find.byKey(const ValueKey('torrent-file-selection-confirm')),
    );
    await tester.pumpAndSettle();

    expect(createCount, 1);
    expect(createdSelection, [0, 1]);
  });

  testWidgets('task card displays the complete file or folder name', (
    tester,
  ) async {
    const longName = '这是一个不能在任务列表中被省略的完整文件或目录名称.mp4';
    final task = DownloadTask.create(
      source: 'https://example.com/$longName',
      outputFolder: '/downloads',
      fileName: longName,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DownloadTaskCard(
            strings: AppStrings.zh,
            task: task,
            onToggle: () {},
            onStart: () {},
            onPause: () {},
            onRemove: () {},
            onCopySource: () {},
            onShowProperties: () {},
            onOpenDetails: () {},
            onOpenFile: () {},
            onShareFile: () {},
            onRedownload: () {},
          ),
        ),
      ),
    );

    final name = tester.widget<Text>(
      find.byKey(ValueKey('task-name-${task.id}')),
    );
    expect(name.data, longName);
    expect(name.maxLines, isNull);
    expect(name.overflow, TextOverflow.visible);
  });

  testWidgets(
    'torrent details shows only selected files with complete metadata and live bytes',
    (tester) async {
      const folderName = '这是一个需要在详情页完整展示的超长 metadata 资源目录名称';
      const firstName = '第一集-这是一个需要完整显示的超长文件名.mp4';
      const skippedName = '不应在详情页显示的未选文件.txt';
      const thirdName = '第三集.mkv';
      final task =
          DownloadTask.create(
            source: 'magnet:?xt=urn:btih:0123456789abcdef',
            outputFolder: '/downloads',
            torrentName: folderName,
            torrentFiles: const [
              TorrentFileEntry(
                index: 0,
                path: '$folderName/第一季/$firstName',
                name: firstName,
                size: 1024,
              ),
              TorrentFileEntry(
                index: 1,
                path: '$folderName/$skippedName',
                name: skippedName,
                size: 2048,
              ),
              TorrentFileEntry(
                index: 2,
                path: '$folderName/$thirdName',
                name: thirdName,
                size: 4096,
              ),
            ],
            selectedTorrentFileIndexes: const [0, 2],
          ).copyWith(
            state: DownloadState.running,
            downloadedBytes: 1536,
            totalBytes: 5120,
          );
      List<TorrentFileEntry>? loadedFiles;

      await tester.pumpWidget(
        MaterialApp(
          home: TorrentFolderPage(
            strings: AppStrings.zh,
            controller: DownloadController(),
            task: task,
            loadFileProgress: (_, files) async {
              loadedFiles = files;
              return const [512, 1024];
            },
          ),
        ),
      );
      await tester.pump();

      expect(loadedFiles?.map((file) => file.index), [0, 2]);
      expect(find.text('资源详情'), findsOneWidget);
      expect(find.text(folderName), findsOneWidget);
      final folder = tester.widget<Text>(
        find.byKey(const ValueKey('torrent-folder-name')),
      );
      expect(folder.maxLines, isNull);
      expect(folder.overflow, TextOverflow.visible);
      expect(find.text(firstName), findsOneWidget);
      expect(find.text(thirdName), findsOneWidget);
      expect(find.text(skippedName), findsNothing);
      expect(find.text('文件格式: MP4'), findsOneWidget);
      expect(find.text('文件大小: 1.0 KB'), findsOneWidget);
      expect(find.text('已下载: 512 B / 1.0 KB'), findsOneWidget);
      expect(find.text(AppStrings.zh.torrentFileProgressHint), findsOneWidget);
      expect(
        find.byKey(const ValueKey('torrent-detail-file-speed-0')),
        findsOneWidget,
      );

      final fileName = tester.widget<Text>(
        find.byKey(const ValueKey('torrent-detail-file-name-0')),
      );
      expect(fileName.maxLines, isNull);
      expect(fileName.overflow, TextOverflow.visible);

      await tester.pumpWidget(
        MaterialApp(
          home: TorrentFolderPage(
            strings: AppStrings.zh,
            controller: DownloadController(),
            task: task.copyWith(state: DownloadState.finished),
            loadFileProgress: (_, files) async =>
                files.map((file) => file.size).toList(growable: false),
          ),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('torrent-detail-file-speed-0')),
        findsNothing,
      );

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('failed task primary action retries without redownloading', (
    tester,
  ) async {
    var starts = 0;
    var redownloads = 0;
    final task = DownloadTask.create(
      source: 'https://example.com/failed.bin',
      outputFolder: '/downloads',
    ).copyWith(state: DownloadState.failed, error: '连接已断开');

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DownloadTaskCard(
            strings: AppStrings.zh,
            task: task,
            onToggle: () {},
            onStart: () => starts += 1,
            onPause: () {},
            onRemove: () {},
            onCopySource: () {},
            onShowProperties: () {},
            onOpenDetails: () {},
            onOpenFile: () {},
            onShareFile: () {},
            onRedownload: () => redownloads += 1,
          ),
        ),
      ),
    );

    await tester.longPress(find.byType(DownloadTaskCard));
    await tester.pumpAndSettle();

    expect(find.text(AppStrings.zh.retry), findsOneWidget);
    expect(find.text(AppStrings.zh.redownload), findsOneWidget);
    await tester.tap(find.text(AppStrings.zh.retry));
    await tester.pumpAndSettle();
    expect(starts, 1);
    expect(redownloads, 0);
  });

  testWidgets('failed task card displays actionable error directly', (
    tester,
  ) async {
    final task = DownloadTask.create(
      source: 'https://example.com/private.bin',
      outputFolder: '/downloads',
    ).copyWith(state: DownloadState.failed, error: '认证失败，请检查账号、密码和访问权限。');

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DownloadTaskCard(
            strings: AppStrings.zh,
            task: task,
            onToggle: () {},
            onStart: () {},
            onPause: () {},
            onRemove: () {},
            onCopySource: () {},
            onShowProperties: () {},
            onOpenDetails: () {},
            onOpenFile: () {},
            onShareFile: () {},
            onRedownload: () {},
          ),
        ),
      ),
    );

    expect(find.text('认证失败，请检查账号、密码和访问权限。'), findsOneWidget);
  });

  test(
    'speed limiter cancellation exits a long delay in a short slice',
    () async {
      var cancelled = false;
      final limiter = DownloadSpeedLimiter.fromKbps(1);
      final stopwatch = Stopwatch()..start();
      final pending = limiter.throttle(
        100 * 1024,
        isCancelled: () => cancelled,
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      cancelled = true;
      await pending;
      stopwatch.stop();
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
    },
  );
}

String _text(WidgetTester tester, String key) {
  return tester.widget<TextField>(find.byKey(ValueKey(key))).controller!.text;
}

Future<bool> _acceptTask({
  required String source,
  required String outputFolder,
  String? fileName,
  String? torrentName,
  List<TorrentFileEntry> torrentFiles = const [],
  List<int>? selectedTorrentFileIndexes,
  String? expectedSha256,
  int? hlsVariantIndex,
  String? hlsAudioLanguage,
  bool hlsKeepTransportStream = false,
  DateTime? scheduledAt,
}) async {
  return true;
}
