part of '../main.dart';

class QueueView extends StatefulWidget {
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
    this.onBatchAction,
    this.incomingCount = 0,
    this.onIncoming,
    this.progressFor,
    super.key,
  });

  final AppStrings strings;
  final ValueListenable<DownloadTask>? Function(DownloadTask)? progressFor;
  final int incomingCount;
  final VoidCallback? onIncoming;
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
  final Future<void> Function(List<String>, String)? onBatchAction;

  @override
  State<QueueView> createState() => _QueueViewState();
}

class _QueueViewState extends State<QueueView> {
  final _search = TextEditingController();
  final _orderCache = QueueOrderCache();
  String? _protocol;
  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final strings = widget.strings,
        tasks = widget.tasks,
        filter = widget.filter;
    final onBatchAction = widget.onBatchAction,
        onFilterChanged = widget.onFilterChanged;
    final onStartTask = widget.onStartTask,
        onPauseTask = widget.onPauseTask,
        onRemoveTask = widget.onRemoveTask;
    final onCopySource = widget.onCopySource,
        onShowProperties = widget.onShowProperties,
        onOpenTaskDetails = widget.onOpenTaskDetails;
    final onOpenFile = widget.onOpenFile,
        onShareFile = widget.onShareFile,
        onRedownloadTask = widget.onRedownloadTask;
    final query = _search.text.trim().toLowerCase();
    final visibleTasks = _orderCache
        .order(tasks)
        .where(
          (task) =>
              _matchesFilter(task, filter) &&
              (_protocol == null || task.protocol == _protocol) &&
              (query.isEmpty ||
                  task.fileName.toLowerCase().contains(query) ||
                  task.source.toLowerCase().contains(query) ||
                  (task.torrentName?.toLowerCase().contains(query) ?? false)),
        )
        .toList(growable: false);

    return QueueSelection(
      ids: visibleTasks.map((task) => task.id).toList(),
      onAction: onBatchAction ?? (_, _) async {},
      builder: (toolbar, wrap) => LayoutBuilder(
        builder: (context, constraints) => Column(
          children: [
            ConstrainedBox(
              // 作者: long。横屏键盘可能只留下百余 dp；允许标题区内部滚动，不能挤掉整个任务列表或产生溢出。
              constraints: BoxConstraints(
                maxHeight: constraints.maxHeight < 300
                    ? constraints.maxHeight * .65
                    : double.infinity,
              ),
              child: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
                  child: Column(
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              strings.tabQueue,
                              key: const ValueKey('queue-page-title'),
                              style: Theme.of(context).textTheme.titleLarge
                                  ?.copyWith(
                                    fontSize: 24,
                                    height: 1.25,
                                    fontWeight: FontWeight.w400,
                                  ),
                            ),
                          ),
                          if (onBatchAction != null &&
                              toolbar.key !=
                                  const ValueKey('queue-selection-expanded'))
                            toolbar,
                          if (widget.incomingCount > 0)
                            IconButton(
                              tooltip: '待处理导入 (${widget.incomingCount})',
                              icon: Badge(
                                label: Text('${widget.incomingCount}'),
                                child: const Icon(Icons.inbox_outlined),
                              ),
                              onPressed: widget.onIncoming,
                            ),
                        ],
                      ),
                      if (onBatchAction != null &&
                          toolbar.key ==
                              const ValueKey('queue-selection-expanded'))
                        toolbar,
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              key: const ValueKey('queue-search'),
                              controller: _search,
                              style: const TextStyle(fontSize: 14),
                              onChanged: (_) => setState(() {}),
                              decoration: InputDecoration(
                                hintText: strings.language == AppLanguage.zh
                                    ? '搜索文件名或链接'
                                    : 'Search name or link',
                                prefixIcon: const Icon(Icons.search, size: 20),
                                isDense: true,
                                suffixIcon: query.isEmpty
                                    ? null
                                    : IconButton(
                                        tooltip: '清除搜索',
                                        icon: const Icon(Icons.close, size: 18),
                                        onPressed: () {
                                          _search.clear();
                                          setState(() {});
                                        },
                                      ),
                              ),
                            ),
                          ),
                          PopupMenuButton<String>(
                            key: const ValueKey('queue-protocol-filter'),
                            // 作者: long。打开筛选时结束搜索焦点，避免菜单关闭后系统自动恢复软键盘并遮住列表。
                            onOpened: () =>
                                FocusManager.instance.primaryFocus?.unfocus(),
                            tooltip: _protocol == null
                                ? '协议筛选'
                                : protocolLabel(_protocol!),
                            icon: Icon(
                              Icons.filter_list,
                              color: _protocol == null
                                  ? Theme.of(
                                      context,
                                    ).colorScheme.onSurfaceVariant
                                  : Theme.of(context).colorScheme.primary,
                            ),
                            onSelected: (value) => setState(
                              () => _protocol = value.isEmpty ? null : value,
                            ),
                            itemBuilder: (_) => [
                              CheckedPopupMenuItem(
                                value: '',
                                checked: _protocol == null,
                                child: Text(
                                  strings.language == AppLanguage.zh
                                      ? '全部协议'
                                      : 'All protocols',
                                ),
                              ),
                              for (final protocol
                                  in (tasks
                                      .map((task) => task.protocol)
                                      .toSet()
                                      .toList()
                                    ..sort()))
                                CheckedPopupMenuItem(
                                  value: protocol,
                                  checked: _protocol == protocol,
                                  child: Text(protocolLabel(protocol)),
                                ),
                            ],
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      QueueFilterTabs(
                        strings: strings,
                        tasks: tasks,
                        selected: filter,
                        onSelected: onFilterChanged,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: visibleTasks.isEmpty
                  ? ListView(
                      padding: EdgeInsets.fromLTRB(
                        20,
                        constraints.maxHeight < 300 ? 0 : 36,
                        20,
                        120,
                      ),
                      children: [
                        if (query.isNotEmpty || _protocol != null)
                          Center(
                            child: Text(
                              strings.language == AppLanguage.zh
                                  ? '没有匹配的任务'
                                  : 'No matching tasks',
                              style: Theme.of(context).textTheme.bodyMedium,
                            ),
                          )
                        else
                          EmptyQueueCard(strings: strings),
                      ],
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 136),
                      itemCount: visibleTasks.length,
                      itemBuilder: (context, index) {
                        final task = visibleTasks[index];
                        Widget card(DownloadTask task) => DownloadTaskCard(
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
                        final progress = widget.progressFor?.call(task);
                        return wrap(
                          task.id,
                          progress == null
                              ? card(task)
                              : ValueListenableBuilder<DownloadTask>(
                                  valueListenable: progress,
                                  builder: (_, current, _) => card(current),
                                ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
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
