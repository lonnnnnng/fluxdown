part of '../main.dart';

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
                                    : task.state == DownloadState.queued &&
                                          task.scheduledAt != null
                                    ? '预约中'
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

class TorrentFolderPage extends StatefulWidget {
  const TorrentFolderPage({
    required this.strings,
    required this.controller,
    required this.task,
    this.loadFileProgress = loadTorrentFileProgress,
    this.initiallySelecting = false,
    super.key,
  });

  final AppStrings strings;
  final DownloadController controller;
  final DownloadTask task;
  final TorrentFileProgressLoader loadFileProgress;
  final bool initiallySelecting;

  @override
  State<TorrentFolderPage> createState() => _TorrentFolderPageState();
}

class _TorrentFolderPageState extends State<TorrentFolderPage> {
  late DownloadTask task = widget.task;
  Timer? _refreshTimer;
  var _fileDownloadedBytes = <int, int?>{};
  var _fileSpeeds = <int, int?>{};
  DateTime? _lastFileProgressAt;
  bool _loadingFileProgress = false;
  late bool _selecting = widget.initiallySelecting;
  final _shareSelection = <int>{};
  final _shareButtonKey = GlobalKey();
  bool _sharing = false;

  bool _completeFile(TorrentFileEntry file) =>
      task.state == DownloadState.finished ||
      _fileDownloadedBytes[file.index] == file.size;

  Future<void> _shareSelected() async {
    if (_sharing || _shareSelection.isEmpty) return;
    final box =
        _shareButtonKey.currentContext?.findRenderObject() as RenderBox?;
    // 作者: long。iPad 的分享面板必须锚定实际按钮；在异步读取文件前保存位置，避免页面离开后使用失效 context。
    final origin = box == null
        ? null
        : box.localToGlobal(Offset.zero) & box.size;
    setState(() => _sharing = true);
    try {
      final root = await Directory(task.outputFolder).resolveSymbolicLinks();
      final files = <XFile>[];
      for (final item in task.selectedTorrentFiles.where(
        (file) => _shareSelection.contains(file.index),
      )) {
        final file = File(_torrentFileOutputPath(task, item));
        final real = await file.resolveSymbolicLinks();
        // 作者: long。仅分享引擎确认完成且仍位于任务目录中的文件，不能把预分配片段或目录链接当成成品。
        if (!_completeFile(item) ||
            !p.isWithin(root, real) ||
            await file.length() != item.size) {
          throw const FormatException('所选文件未完成或已移动');
        }
        files.add(XFile(real));
      }
      if (files.isEmpty || !mounted) return;
      await SharePlus.instance.share(
        ShareParams(files: files, sharePositionOrigin: origin),
      );
    } catch (_) {
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('无法分享'),
            content: const Text('请确认所选文件已下载完成且仍在保存目录中。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('确定'),
              ),
            ],
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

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
      _fileSpeeds = <int, int?>{};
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
      final speeds = <int, int?>{};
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
            : null;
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
        actions: [
          IconButton(
            tooltip: _selecting ? '取消选择' : '选择文件',
            onPressed: () => setState(() {
              _selecting = !_selecting;
              _shareSelection.clear();
            }),
            icon: Icon(_selecting ? Icons.close : Icons.checklist),
          ),
          if (_selecting)
            IconButton(
              key: _shareButtonKey,
              tooltip: '分享所选文件',
              onPressed: _shareSelection.isEmpty || _sharing
                  ? null
                  : _shareSelected,
              icon: const Icon(Icons.ios_share),
            ),
        ],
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
            final row = _TorrentFileRow(
              strings: widget.strings,
              task: task,
              file: file,
              metrics: metrics,
              onTap: () => _openTorrentFile(file),
            );
            if (!_selecting) return row;
            return Row(
              children: [
                Checkbox(
                  value: _shareSelection.contains(file.index),
                  onChanged: !_completeFile(file) || _sharing
                      ? null
                      : (value) => setState(() {
                          if (value == true) {
                            _shareSelection.add(file.index);
                          } else {
                            _shareSelection.remove(file.index);
                          }
                        }),
                ),
                Expanded(child: row),
              ],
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
                                      metrics.speedBytesPerSecond == null
                                          ? '--'
                                          : _formatSpeed(
                                              metrics.speedBytesPerSecond!,
                                            ),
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
  final int? speedBytesPerSecond;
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
  // 文件进度只采用引擎统计；缺失保持未知，不能把磁盘分配空间当作有效下载字节。
  final current = downloadedBytes?.clamp(0, file.size).toInt();
  return _TorrentFileMetrics(
    downloadedBytes: current,
    progress: current == null ? null : current / file.size,
    speedBytesPerSecond: speedBytesPerSecond,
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
    this.onEdit,
    super.key,
  });

  final AppStrings strings;
  final DownloadTask task;
  final String filePath;
  final VoidCallback? onEdit;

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
          if (onEdit != null)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: onEdit,
                icon: const Icon(Icons.edit_outlined),
                label: const Text('编辑与预约'),
              ),
            ),
          if (task.scheduledAt != null)
            PropertyRow(
              label: '预约开始',
              value: _formatDateTime(task.scheduledAt),
            ),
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
