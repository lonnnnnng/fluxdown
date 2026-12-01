part of '../main.dart';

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
    this.initialSource = '',
    this.onBatchImport,
    this.onInspectCancellable,
    super.key,
  });

  final AppStrings strings;
  final String initialSource;
  final VoidCallback? onBatchImport;
  final Future<TorrentMetadata?> Function(String, PreviewCancellation)?
  onInspectCancellable;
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
    String? hlsAudioLanguage,
    bool hlsKeepTransportStream,
    DateTime? scheduledAt,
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
    String? hlsAudioLanguage,
    bool hlsKeepTransportStream,
    DateTime? scheduledAt,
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
  final hlsAudioController = TextEditingController();
  List<Map<String, Object?>> hlsChoices = [];
  String? hlsChoiceSource;
  bool readingHls = false;
  PreviewCancellation? _preview;

  Future<void> readHlsChoices() async {
    final source = sourceController.text.trim();
    _preview?.cancel();
    final cancellation = _preview = PreviewCancellation();
    setState(() {
      readingHls = true;
      errorText = null;
    });
    try {
      final choices = await FluxDownCoreBridge.inspectHlsVariants(
        source,
        cancellation: cancellation,
      );
      if (!mounted ||
          busy ||
          cancellation.cancelled ||
          _preview != cancellation ||
          sourceController.text.trim() != source) {
        return;
      }
      setState(() {
        hlsChoices = choices;
        hlsChoiceSource = source;
        hlsVariantController.text = choices.isEmpty
            ? ''
            : '${choices.first['index']}';
        hlsAudioController.clear();
      });
    } catch (error) {
      if (mounted &&
          !cancellation.cancelled &&
          _preview == cancellation &&
          sourceController.text.trim() == source) {
        setState(() => errorText = '$error');
      }
    } finally {
      if (mounted && _preview == cancellation) {
        setState(() => readingHls = false);
      }
    }
  }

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
  DateTime? scheduledAt;

  AppStrings get strings => widget.strings;

  Future<void> chooseScheduledAt() async {
    final now = DateTime.now();
    final initial = scheduledAt?.isAfter(now) == true
        ? scheduledAt!
        : now.add(const Duration(minutes: 5));
    final date = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: now,
      lastDate: DateTime(now.year + 5, 12, 31),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
    );
    if (time == null || !mounted) return;
    setState(
      () => scheduledAt = DateTime(
        date.year,
        date.month,
        date.day,
        time.hour,
        time.minute,
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    outputFolderController.text = widget.defaultOutputFolder;
    sourceController.text = widget.initialSource;
    fileNameController.text = widget.initialSource.isEmpty
        ? ''
        : suggestedFileName(widget.initialSource);
    unawaited(refreshStorageStats());
  }

  @override
  void dispose() {
    _preview?.cancel();
    sourceController.dispose();
    fileNameController.dispose();
    outputFolderController.dispose();
    sha256Controller.dispose();
    hlsVariantController.dispose();
    hlsAudioController.dispose();
    super.dispose();
  }

  Future<void> createFromInput() async {
    _preview?.cancel();
    readingHls = false;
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
        _preview?.cancel();
        final cancellation = _preview = PreviewCancellation();
        final metadata = widget.onInspectCancellable == null
            ? await widget.onInspectTorrentMetadata(normalized)
            : await widget.onInspectCancellable!(normalized, cancellation);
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
      if (scheduledAt != null && !scheduledAt!.isAfter(DateTime.now())) {
        setState(() => errorText = '预约时间必须晚于当前时间');
        return;
      }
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
              hlsAudioLanguage: hlsAudioController.text.trim().isEmpty
                  ? null
                  : hlsAudioController.text.trim(),
              hlsKeepTransportStream: hlsKeepTransportStream,
              scheduledAt: scheduledAt?.toUtc(),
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
              hlsAudioLanguage: hlsAudioController.text.trim().isEmpty
                  ? null
                  : hlsAudioController.text.trim(),
              hlsKeepTransportStream: hlsKeepTransportStream,
              scheduledAt: scheduledAt?.toUtc(),
            );
      if (!mounted) return;
      if (created) {
        Navigator.of(context).pop(true);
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
    _preview?.cancel();
    if (hlsChoiceSource != source.trim()) {
      if (hlsChoiceSource != null) hlsVariantController.clear();
      hlsChoices = [];
      hlsChoiceSource = null;
      hlsAudioController.clear();
    }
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
                    if (widget.onBatchImport != null)
                      IconButton(
                        tooltip: '批量导入',
                        onPressed: busy ? null : widget.onBatchImport,
                        icon: const Icon(Icons.playlist_add),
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
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: busy ? null : chooseScheduledAt,
                              icon: const Icon(Icons.schedule),
                              label: Text(
                                scheduledAt == null
                                    ? (chinese ? '预约开始' : 'Schedule start')
                                    : _formatDateTime(scheduledAt),
                              ),
                            ),
                          ),
                          if (scheduledAt != null)
                            IconButton(
                              tooltip: chinese ? '取消预约' : 'Clear schedule',
                              onPressed: busy
                                  ? null
                                  : () => setState(() => scheduledAt = null),
                              icon: const Icon(Icons.close),
                            ),
                        ],
                      ),
                      if (scheduledAt != null)
                        Text(
                          chinese
                              ? '应用退出或被系统停止后，需重新打开应用。'
                              : 'Reopen the app if it is closed or stopped by the system.',
                          style: Theme.of(context).textTheme.bodySmall,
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
                                TextButton.icon(
                                  onPressed: busy || readingHls
                                      ? null
                                      : readHlsChoices,
                                  icon: const Icon(Icons.refresh, size: 18),
                                  label: Text(
                                    readingHls ? '正在读取…' : '读取清晰度与音轨',
                                  ),
                                ),
                                if (hlsChoices.isNotEmpty &&
                                    hlsChoiceSource ==
                                        sourceController.text.trim()) ...[
                                  DropdownButtonFormField<int>(
                                    initialValue:
                                        hlsChoices.any(
                                          (item) =>
                                              item['index'] ==
                                              int.tryParse(
                                                hlsVariantController.text,
                                              ),
                                        )
                                        ? int.parse(hlsVariantController.text)
                                        : hlsChoices.first['index'] as int,
                                    decoration: const InputDecoration(
                                      labelText: '清晰度',
                                    ),
                                    items: [
                                      for (
                                        var i = 0;
                                        i < hlsChoices.length;
                                        i++
                                      )
                                        DropdownMenuItem(
                                          value: hlsChoices[i]['index'] as int,
                                          child: Text(
                                            '${hlsChoices[i]['resolution'] ?? '轨道 ${i + 1}'} · ${hlsChoices[i]['bandwidth']} bps',
                                          ),
                                        ),
                                    ],
                                    onChanged: busy
                                        ? null
                                        : (index) => setState(() {
                                            hlsVariantController.text =
                                                '$index';
                                            hlsAudioController.clear();
                                          }),
                                  ),
                                  DropdownButtonFormField<String>(
                                    key: ValueKey(
                                      'audio-${hlsVariantController.text}-$hlsChoiceSource',
                                    ),
                                    initialValue: '',
                                    decoration: const InputDecoration(
                                      labelText: '音轨',
                                    ),
                                    items: [
                                      const DropdownMenuItem(
                                        value: '',
                                        child: Text('默认音轨'),
                                      ),
                                      for (final language
                                          in ((hlsChoices.firstWhere(
                                                        (item) =>
                                                            item['index'] ==
                                                            int.tryParse(
                                                              hlsVariantController
                                                                  .text,
                                                            ),
                                                        orElse: () =>
                                                            hlsChoices.first,
                                                      )['audio_languages']
                                                      as List?) ??
                                                  [])
                                              .toSet())
                                        DropdownMenuItem(
                                          value: '$language',
                                          child: Text('$language'),
                                        ),
                                    ],
                                    onChanged: busy
                                        ? null
                                        : (value) => setState(
                                            () => hlsAudioController.text =
                                                value ?? '',
                                          ),
                                  ),
                                ] else
                                  TextField(
                                    controller: hlsAudioController,
                                    enabled: !busy,
                                    decoration: const InputDecoration(
                                      labelText: '音轨语言或名称',
                                      hintText: '留空使用默认音轨，例如 zh / en',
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
