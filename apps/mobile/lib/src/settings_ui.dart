part of '../main.dart';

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
    this.onMaintenance,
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
  final VoidCallback? onMaintenance;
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
                    title: '备份与诊断',
                    subtitle: '恢复任务、导出脱敏诊断',
                    trailing: IconButton(
                      tooltip: '打开',
                      onPressed: onMaintenance,
                      icon: const Icon(Icons.chevron_right),
                    ),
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
