use crate::{
    CancelToken, DEFAULT_RETRY_ATTEMPTS, DownloadEngine, DownloadError, DownloadOptions,
    DownloadProgress, DownloadState, DownloadTask, Protocol, TaskStore, TaskStoreError,
    sanitize_download_file_name,
};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};
use thiserror::Error;
use tokio::sync::watch;
use tokio::task::JoinSet;

mod observer;
mod progress;
use crate::store::ProgressUpdate;
use progress::ProgressWriter;

const STALE_RUNNING_TASK_TIMEOUT: Duration = Duration::from_secs(5 * 60);

#[derive(Debug, Error)]
pub enum QueueRunnerError {
    #[error(transparent)]
    Store(#[from] TaskStoreError),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TaskRunReport {
    pub task: DownloadTask,
    pub summary: Option<crate::DownloadSummary>,
}

struct RunAttemptReport {
    report: TaskRunReport,
    retryable: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QueueRunReport {
    pub total_queued: usize,
    pub started: usize,
    pub finished: usize,
    #[serde(default)]
    pub handed_off: usize,
    pub failed: usize,
    pub tasks: Vec<DownloadTask>,
}

impl TaskRunReport {
    pub fn redacted_for_display(&self) -> Self {
        Self {
            task: self.task.redacted_for_display(),
            summary: self.summary.clone(),
        }
    }
}

impl QueueRunReport {
    pub fn redacted_for_display(&self) -> Self {
        Self {
            total_queued: self.total_queued,
            started: self.started,
            finished: self.finished,
            handed_off: self.handed_off,
            failed: self.failed,
            tasks: self
                .tasks
                .iter()
                .map(DownloadTask::redacted_for_display)
                .collect(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct QueueRunnerOptions {
    pub retry_attempts: usize,
    pub download: DownloadOptions,
    pub restart_existing: bool,
    pub concurrency: Option<usize>,
    pub task_ids: Option<HashSet<String>>,
    pub wait_for_capacity: bool,
    /// 作者: long。定时触发只能领取仍排队且已到期的任务，不能把用户暂停当成手动继续。
    pub respect_schedule: bool,
    pub include_task_reports: bool,
    pub total_speed_limit_bps: Option<u64>,
}

impl Default for QueueRunnerOptions {
    fn default() -> Self {
        Self {
            retry_attempts: DEFAULT_RETRY_ATTEMPTS,
            download: DownloadOptions::default(),
            restart_existing: false,
            concurrency: None,
            task_ids: None,
            wait_for_capacity: false,
            respect_schedule: false,
            include_task_reports: true,
            total_speed_limit_bps: None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct QueueRunner {
    store: TaskStore,
    engine: DownloadEngine,
}

impl QueueRunner {
    pub fn new(store: TaskStore) -> Self {
        Self {
            store,
            engine: DownloadEngine::new(),
        }
    }

    pub async fn run_queued(&self, concurrency: usize) -> Result<QueueRunReport, QueueRunnerError> {
        self.run_queued_with_options(concurrency, QueueRunnerOptions::default())
            .await
    }

    pub async fn run_queued_with_options(
        &self,
        concurrency: usize,
        options: QueueRunnerOptions,
    ) -> Result<QueueRunReport, QueueRunnerError> {
        let concurrency = concurrency.max(1);
        // 作者: long。先整体检查可领取任务的路径，旧相对路径不能让部分任务已启动后再中断整个批次。
        let allowed = options.task_ids.as_ref();
        for task in self.store.list().await?.into_iter().filter(|task| {
            task.ready_to_queue_run() && allowed.is_none_or(|ids| ids.contains(&task.id))
        }) {
            ensure_bound_paths(&task)?;
        }
        self.store
            .recover_stale_running(STALE_RUNNING_TASK_TIMEOUT)
            .await?;
        let progress_writer = ProgressWriter::start(self.store.clone());
        let mut join_set: JoinSet<(String, Result<(bool, TaskRunReport), QueueRunnerError>)> =
            JoinSet::new();
        let mut active_ids = HashSet::new();
        let mut seen_queued_ids = HashSet::new();
        let mut total_queued = 0;
        let mut tasks = Vec::new();
        let mut started = 0;
        let mut finished = 0;
        let mut handed_off = 0;
        let mut failed = 0;
        let shutdown = CancelToken::default();

        // 作者: long
        // 队列运行句柄持续观察 store，而不是只消费启动瞬间的 queued 快照。
        // 这样任务 A 运行期间加入的任务 B 可以及时填充空闲槽位，不会无故停留在排队中。
        let mut poll_interval = tokio::time::interval(Duration::from_millis(250));
        let result = async {
            loop {
                let snapshot = self.store.scheduling_snapshot().await?;
                let external_running = snapshot
                    .iter()
                    .filter(|(id, state)| {
                        *state == DownloadState::Running && !active_ids.contains(id)
                    })
                    .count();
                let queued = snapshot
                    .into_iter()
                    .filter(|(id, state)| {
                        *state == DownloadState::Queued
                            && !active_ids.contains(id)
                            && options.task_ids.as_ref().is_none_or(|ids| ids.contains(id))
                    })
                    .map(|(id, _)| id)
                    .collect::<Vec<_>>();
                let queued_count = queued.len();

                for id in &queued {
                    if seen_queued_ids.insert(id.clone()) {
                        total_queued += 1;
                    }
                }

                let available_slots =
                    concurrency.saturating_sub(external_running.saturating_add(active_ids.len()));
                for task_id in queued.into_iter().take(available_slots) {
                    let task = match self.store.queued_task(&task_id).await? {
                        Some(task) => task,
                        None => continue,
                    };
                    active_ids.insert(task_id.clone());
                    let store = self.store.clone();
                    let engine = self.engine.clone();
                    let progress_writer = Arc::clone(&progress_writer);
                    let task_options = options.clone();
                    let shutdown = shutdown.clone();
                    join_set.spawn(async move {
                        let result = run_one_with_retry(
                            store,
                            engine,
                            task,
                            progress_writer,
                            task_options,
                            Some(concurrency),
                            shutdown,
                        )
                        .await;
                        (task_id, result)
                    });
                }

                if join_set.is_empty() {
                    if queued_count == 0
                        || (available_slots == 0
                            && external_running > 0
                            && !options.wait_for_capacity)
                    {
                        break;
                    }
                    // 作者: long
                    // 显式选中的任务等待其他执行器释放槽位；通用扫描保留无本地传输时交还控制权的旧行为。
                    poll_interval.tick().await;
                    continue;
                }

                tokio::select! {
                    result = join_set.join_next() => {
                        let Some(result) = result else { continue };
                        let (task_id, task_result) = result.map_err(|error| {
                            QueueRunnerError::Store(TaskStoreError::Io(std::io::Error::other(
                                format!("queue task join failed: {error}"),
                            )))
                        })?;
                        active_ids.remove(&task_id);
                        let (claimed, report) = task_result?;
                        if !claimed {
                            poll_interval.tick().await;
                            continue;
                        }
                        started += 1;
                        let task = report.task;
                        match task.state {
                            DownloadState::Finished => finished += 1,
                            DownloadState::HandedOff => handed_off += 1,
                            DownloadState::Failed => failed += 1,
                            _ => {}
                        }
                        // 作者: long。GUI 从 store 刷新详情，持续队列无需再累积一份已完成任务的完整元数据。
                        if options.include_task_reports {
                            tasks.push(task);
                        }
                    }
                    _ = poll_interval.tick() => {}
                }
            }

            Ok(QueueRunReport {
                total_queued,
                started,
                finished,
                handed_off,
                failed,
                tasks,
            })
        }
        .await;
        if result.is_err() {
            // 作者: long。队列读取失败时先取消并等待传输收尾，不能直接丢弃 JoinSet 留下后台观察者。
            shutdown.cancel();
            while join_set.join_next().await.is_some() {}
        }
        result
    }

    pub async fn run_task(&self, id: &str) -> Result<TaskRunReport, QueueRunnerError> {
        self.run_task_with_options(id, QueueRunnerOptions::default())
            .await
    }

    pub async fn run_task_with_options(
        &self,
        id: &str,
        options: QueueRunnerOptions,
    ) -> Result<TaskRunReport, QueueRunnerError> {
        self.store
            .recover_stale_running(STALE_RUNNING_TASK_TIMEOUT)
            .await?;
        let original = self.store.get(id).await?;
        ensure_bound_paths(&original)?;
        let task = if options.restart_existing {
            self.store.request_restart(id).await?
        } else {
            let task = original;
            if options.respect_schedule && task.state != DownloadState::Queued {
                return Ok(TaskRunReport {
                    task,
                    summary: None,
                });
            }
            if !options.respect_schedule
                && (task.state == DownloadState::Failed
                    || (task.scheduled_at_ms.is_some()
                        && matches!(task.state, DownloadState::Queued | DownloadState::Paused)))
            {
                let Some(prepared) = self.store.prepare_manual_start(&task).await? else {
                    return Ok(TaskRunReport {
                        task: self.store.get(id).await?,
                        summary: None,
                    });
                };
                prepared
            } else {
                task
            }
        };
        if !options.restart_existing
            && matches!(
                task.state,
                DownloadState::Finished | DownloadState::HandedOff | DownloadState::Running
            )
        {
            return Ok(TaskRunReport {
                task,
                summary: None,
            });
        }
        let concurrency = options.concurrency;
        run_one_with_retry(
            self.store.clone(),
            self.engine.clone(),
            task,
            ProgressWriter::start(self.store.clone()),
            options,
            concurrency,
            CancelToken::default(),
        )
        .await
        .map(|(_, report)| report)
    }
}

async fn run_one_with_retry(
    store: TaskStore,
    engine: DownloadEngine,
    mut task: DownloadTask,
    progress_writer: Arc<ProgressWriter>,
    options: QueueRunnerOptions,
    concurrency: Option<usize>,
    shutdown: CancelToken,
) -> Result<(bool, TaskRunReport), QueueRunnerError> {
    // 作者: long。所有宿主都必须拒绝旧相对路径，不能只在 CLI 首次扫描校验后又领取外部新写入的未绑定任务。
    ensure_bound_paths(&task)?;
    let Some(_execution_guard) = store.try_lock_task(&task.id).await? else {
        return Ok((
            false,
            TaskRunReport {
                task,
                summary: None,
            },
        ));
    };
    let max_attempts = options.retry_attempts.saturating_add(1);
    let restart = options.restart_existing || task.restart_pending;
    // 作者: long
    // 每任务限速优先于队列全局限速：任务自带配置是用户对单任务的显式意愿，
    // 没配置时保持全局策略不变。
    let mut download_options = options.download.clone();
    if options.total_speed_limit_bps.is_some() {
        download_options.speed_limit_bps = None;
    }
    download_options.total_budget = Some(crate::bandwidth::BandwidthBudget::shared(
        &store.path().to_string_lossy(),
        options.total_speed_limit_bps,
    ));
    // 作者: long
    // 移动端凭据只在本次运行参数中按任务 ID 取出，绝不回写 DownloadTask 或 queue.json。
    download_options.runtime_credential =
        options.download.runtime_credentials.get(&task.id).cloned();
    if let Some(limit) = task.speed_limit_mbps
        && limit.is_finite()
        && limit > 0.0
    {
        download_options.speed_limit_bps = Some((limit * 1024.0 * 1024.0).round().max(1.0) as u64);
    }
    let mut claimed_any = false;
    for attempt in 0..max_attempts {
        let Some(claimed) = claim_attempt(
            &store,
            &task,
            (restart && attempt == 0) || task.restart_pending,
            concurrency,
            claimed_any,
            &shutdown,
        )
        .await?
        else {
            let task = store.get(&task.id).await.unwrap_or(task);
            return Ok((
                claimed_any,
                TaskRunReport {
                    task,
                    summary: None,
                },
            ));
        };
        claimed_any = true;
        task = claimed;
        // 作者: long
        // 取得执行锁后由下载引擎统一清理重下产物和 HLS 缓存；自动重试继续复用本次断点。
        let attempt_options = download_options.clone().with_restart_existing(
            ((restart || download_options.restart_existing) && attempt == 0)
                || task.restart_pending,
        );
        let attempt_report = run_one(
            store.clone(),
            engine.clone(),
            task,
            Arc::clone(&progress_writer),
            attempt_options,
            shutdown.clone(),
        )
        .await?;
        let report = attempt_report.report;

        if report.task.state != DownloadState::Failed
            || !attempt_report.retryable
            || attempt + 1 >= max_attempts
        {
            return Ok((true, report));
        }

        task = report.task;
        task.error = None;
    }

    unreachable!("retry loop always returns after the final attempt")
}

fn ensure_bound_paths(task: &DownloadTask) -> Result<(), TaskStoreError> {
    if task.output_dir.is_relative()
        || (task.protocol == Protocol::Torrent
            && url::Url::parse(&task.source).is_err()
            && Path::new(&task.source).is_relative())
    {
        return Err(TaskStoreError::Io(std::io::Error::other(format!(
            "旧任务未记录创建目录，请先执行 fluxdown bind-paths {} --base-dir <原工作目录>",
            task.id
        ))));
    }
    Ok(())
}

async fn claim_attempt(
    store: &TaskStore,
    expected: &DownloadTask,
    restart: bool,
    concurrency: Option<usize>,
    retrying: bool,
    shutdown: &CancelToken,
) -> Result<Option<DownloadTask>, TaskStoreError> {
    loop {
        if shutdown.is_cancelled() {
            return Ok(None);
        }
        if let Some(task) = store.claim_task(expected, restart, concurrency).await? {
            return Ok(Some(task));
        }
        let current = match store.get(&expected.id).await {
            Ok(task) => task,
            Err(TaskStoreError::NotFound(_)) => return Ok(None),
            Err(error) => return Err(error),
        };
        if !retrying
            || current.state != expected.state
            || current.updated_at_ms != expected.updated_at_ms
        {
            return Ok(None);
        }
        // 作者: long
        // 失败到重试之间的槽位可能被另一调度器占用；等待容量而不消耗重试次数，
        // 每次仍核对用户是否已暂停、继续或删除任务，避免丢掉剩余重试预算。
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

async fn run_one(
    store: TaskStore,
    engine: DownloadEngine,
    mut task: DownloadTask,
    progress_writer: Arc<ProgressWriter>,
    download_options: DownloadOptions,
    shutdown: CancelToken,
) -> Result<RunAttemptReport, QueueRunnerError> {
    let cancel = CancelToken::default();
    let mut work_guard = RunningWorkGuard {
        cancel: cancel.clone(),
        observers: Vec::new(),
        store: store.clone(),
        task_id: task.id.clone(),
        settled: false,
    };
    // 作者: long。慢盘时只保留最新进度，避免每个网络块排队累积无界内存。
    let (progress_tx, mut progress_rx) = watch::channel::<Option<DownloadProgress>>(None);
    let progress_task = {
        let task_id = task.id.clone();
        let cancel = cancel.clone();
        tokio::spawn(async move {
            let mut last_speed_sample_at = Instant::now();
            let mut last_speed_sample_bytes = None;
            while progress_rx.changed().await.is_ok() {
                // 作者: long
                // Torrent/Magnet 在等待首个 Peer 时通常会先拿到总大小但仍是 0 字节；
                // 这次快照也要落盘，否则移动端只能显示“0 B/未知”，用户无法区分
                // 正在等待节点和元数据尚未解析完成。
                let Some(progress) = progress_rx.borrow_and_update().clone() else {
                    continue;
                };
                let speed_elapsed = last_speed_sample_at.elapsed();
                let current_speed = if speed_elapsed.is_zero() {
                    0
                } else {
                    // 作者: long。首个回调包含恢复前的字节，只作基线，不能算成本轮下载速度。
                    let delta = last_speed_sample_bytes
                        .map(|bytes| progress.downloaded_bytes.saturating_sub(bytes))
                        .unwrap_or(0);
                    (delta as f64 / speed_elapsed.as_secs_f64()).round() as u64
                };
                last_speed_sample_at = Instant::now();
                last_speed_sample_bytes = Some(progress.downloaded_bytes);
                match progress_writer
                    .submit(ProgressUpdate {
                        id: task_id.clone(),
                        downloaded: progress.downloaded_bytes,
                        total: progress.total_bytes,
                        speed: current_speed,
                        cancel: cancel.clone(),
                    })
                    .await
                {
                    Ok(true) => {}
                    Ok(false) => {
                        cancel.cancel();
                    }
                    Err(TaskStoreError::NotFound(_)) => {
                        cancel.cancel();
                    }
                    Err(_) => {
                        cancel.cancel();
                        break;
                    }
                }
            }
        })
    };
    let observation =
        observer::StateObserver::observe(store.clone(), task.id.clone(), cancel.clone(), shutdown);
    work_guard.observers.push(progress_task.abort_handle());

    let progress_callback = {
        let progress_tx = progress_tx.clone();
        Arc::new(move |progress: DownloadProgress| {
            progress_tx.send_replace(Some(progress));
        }) as Arc<dyn Fn(DownloadProgress) + Send + Sync>
    };

    let request = request_with_hls_overrides(task.request(), download_options.clone());

    let mut retryable = false;
    let mut paused_snapshot_time = None;
    let defer_hls = download_options.hls_native_finalize
        && task.protocol == Protocol::M3u8
        && !task.hls_keep_transport_stream;
    let mut summary = match engine
        .download_with_control_and_options(
            request,
            Some(progress_callback),
            Some(cancel),
            download_options,
        )
        .await
    {
        Ok(summary) => {
            task.completed_output_path = summary
                .output_path
                .strip_prefix(&task.output_dir)
                .ok()
                .map(Path::to_path_buf);
            if let Some(display_name) = summary.display_name.clone() {
                // 作者: long
                // 下载完成后以核心下载器确认的真实产物名刷新任务卡片，Torrent/Magnet 不再停留在种子文件名或 magnet-download。
                task.file_name = Some(display_name);
            }
            if summary.backend == crate::Backend::BuiltIn {
                // 作者: long
                // 下载句柄结束不代表移动媒体可用；待平台封装的产物落为可恢复的暂停态，保留明确阶段标记。
                task.hls_pending_finalize = defer_hls;
                task.set_state(if defer_hls {
                    DownloadState::Paused
                } else {
                    DownloadState::Finished
                });
                task.set_progress(summary.bytes_written, summary.total_bytes);
            } else {
                // 作者: long
                // aMule/系统 URL handler 返回成功只代表链接已交给外部客户端；外部客户端没有状态回传时不能写入 Finished 或伪造文件进度。
                task.mark_handed_off(summary.backend);
                task.set_progress(0, None);
            }
            task.error = None;
            Some(summary)
        }
        Err(DownloadError::Paused) => {
            if let Ok(current) = store.get(&task.id).await {
                if current.state == DownloadState::Paused && !current.restart_pending {
                    paused_snapshot_time = Some(current.updated_at_ms);
                }
                task = current;
            }
            task.set_state(DownloadState::Paused);
            if !matches!(
                task.protocol,
                Protocol::Torrent | Protocol::Magnet | Protocol::M3u8
            ) && let Some(size) = partial_file_size(&task).await
            {
                task.set_progress(size, task.total_bytes);
            }
            task.error = None;
            None
        }
        Err(error) => {
            // 作者: long
            // 自动重试必须依据原始错误类型决定；先记录分类结果，再把安全且可操作的提示写入任务，避免认证/权限/磁盘错误反复执行。
            retryable = error.is_retryable();
            task.fail(error.user_message());
            None
        }
    };

    drop(progress_tx);
    let _ = progress_task.await;
    drop(observation);

    // 作者: long
    // 用户删除运行中任务时，删除动作本身就是取消并移出队列；下载协程收尾不能把任务重新写回，也不能让队列运行因为 NotFound 失败。
    // 作者: long。临时读写错误可能很快恢复；只重试锁内终态提交，不覆盖损坏文件或重新启动网络。
    let deadline = Instant::now() + Duration::from_secs(2);
    let finish_result = loop {
        let result = store
            .finish_attempt(task.clone(), paused_snapshot_time)
            .await;
        if matches!(result, Err(TaskStoreError::Io(_) | TaskStoreError::Json(_)))
            && Instant::now() < deadline
        {
            tokio::time::sleep(Duration::from_millis(100)).await;
            continue;
        }
        break result;
    };
    let task = match finish_result {
        Ok(task) => task,
        Err(TaskStoreError::NotFound(_)) => {
            // 作者: long
            // 删除和最后一个下载块可能同时完成；队列已删除时按用户取消收尾，不再计入下载成功。
            task.set_state(DownloadState::Paused);
            task.error = None;
            summary = None;
            task
        }
        Err(error) => return Err(error.into()),
    };
    if matches!(task.state, DownloadState::Queued | DownloadState::Paused) {
        summary = None;
    }
    work_guard.settled = true;
    Ok(RunAttemptReport {
        report: TaskRunReport { task, summary },
        retryable,
    })
}

struct RunningWorkGuard {
    cancel: CancelToken,
    observers: Vec<tokio::task::AbortHandle>,
    store: TaskStore,
    task_id: String,
    settled: bool,
}

impl Drop for RunningWorkGuard {
    fn drop(&mut self) {
        // 作者: long。上层 Future 被取消或 panic 时也通知阻塞协议停机，并回收独立观察任务。
        self.cancel.cancel();
        for observer in &self.observers {
            observer.abort();
        }
        if !self.settled {
            self.store.note_interrupted_run(&self.task_id);
        }
    }
}

fn request_with_hls_overrides(
    mut request: crate::DownloadRequest,
    options: DownloadOptions,
) -> crate::DownloadRequest {
    // 作者: long
    // start/run 的命令行选项是本次运行的临时覆盖；任务已保存的 HLS 选项仍作为默认值，
    // 这样既能复用队列配置，也允许脚本用 --hls-variant-index/--hls-keep-ts 临时选择输出。
    if options.hls_variant_index.is_some() {
        request.hls_variant_index = options.hls_variant_index;
    }
    if options.hls_keep_transport_stream {
        request.hls_keep_transport_stream = Some(true);
    }
    request
}

async fn partial_file_size(task: &DownloadTask) -> Option<u64> {
    for path in output_file_candidates(task) {
        if let Ok(metadata) = tokio::fs::metadata(path).await
            && metadata.is_file()
        {
            return Some(metadata.len());
        }
    }
    None
}

fn output_file_candidates(task: &DownloadTask) -> Vec<PathBuf> {
    let file_name = task.file_name.clone().unwrap_or_else(|| {
        task.source
            .split('?')
            .next()
            .unwrap_or(&task.source)
            .rsplit('/')
            .next()
            .filter(|segment| !segment.is_empty())
            .unwrap_or("download.bin")
            .to_string()
    });
    let file_name = sanitize_download_file_name(&file_name, "download.bin");
    let primary = task.output_dir.join(&file_name);
    let mut candidates = Vec::new();
    match task.protocol {
        Protocol::M3u8 => {
            let base = PathBuf::from(&file_name);
            candidates.push(task.output_dir.join(base.with_extension("mp4")));
            candidates.push(
                task.output_dir
                    .join(PathBuf::from(&file_name).with_extension("ts")),
            );
        }
        Protocol::Torrent | Protocol::Magnet => {
            if task.file_name.is_some() {
                candidates.push(primary.clone());
            }
        }
        _ => candidates.push(primary.clone()),
    }
    candidates.push(range_temp_output_path(&primary));
    candidates
}

fn range_temp_output_path(output_path: &Path) -> PathBuf {
    let file_name = output_path
        .file_name()
        .and_then(|value| value.to_str())
        .unwrap_or("download.bin");
    output_path.with_file_name(format!(".{file_name}.part"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::DownloadRequest;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[test]
    fn output_file_candidates_sanitize_legacy_task_file_name() {
        let temp_dir = tempfile::tempdir().unwrap();
        let mut task = DownloadTask::from_request(DownloadRequest::new(
            "https://example.com/archive.zip",
            temp_dir.path(),
        ));
        task.file_name = Some("../legacy:name.zip".to_string());

        let candidates = output_file_candidates(&task);

        assert!(candidates.contains(&temp_dir.path().join("_legacy_name.zip")));
        assert!(!candidates.contains(&temp_dir.path().join("../legacy:name.zip")));
    }

    #[test]
    fn runner_hls_options_override_saved_task_only_when_provided() {
        let mut request = DownloadRequest::new("https://example.com/master.m3u8", "/tmp");
        request.hls_variant_index = Some(0);
        request.hls_keep_transport_stream = Some(false);

        let options = DownloadOptions::default().with_hls_options(Some(2), true);
        let overridden = request_with_hls_overrides(request.clone(), options);
        assert_eq!(overridden.hls_variant_index, Some(2));
        assert_eq!(overridden.hls_keep_transport_stream, Some(true));

        let unchanged = request_with_hls_overrides(request, DownloadOptions::default());
        assert_eq!(unchanged.hls_variant_index, Some(0));
        assert_eq!(unchanged.hls_keep_transport_stream, Some(false));
    }

    #[tokio::test]
    async fn run_empty_queue() {
        let path =
            std::env::temp_dir().join(format!("fluxdown-runner-{}.json", uuid::Uuid::new_v4()));
        let store = TaskStore::new(&path);
        let report = QueueRunner::new(store).run_queued(2).await.unwrap();
        assert_eq!(report.total_queued, 0);
        assert_eq!(report.started, 0);
        let _ = tokio::fs::remove_file(path).await;
    }

    #[tokio::test]
    async fn run_queue_respects_already_running_tasks() {
        let path =
            std::env::temp_dir().join(format!("fluxdown-runner-{}.json", uuid::Uuid::new_v4()));
        let store = TaskStore::new(&path);
        let running = store
            .enqueue(DownloadRequest::new(
                "http://127.0.0.1:9/running.bin",
                std::env::temp_dir(),
            ))
            .await
            .unwrap();
        let queued = store
            .enqueue(DownloadRequest::new(
                "http://127.0.0.1:9/queued.bin",
                std::env::temp_dir(),
            ))
            .await
            .unwrap();
        let mut running_task = running.clone();
        running_task.set_state(DownloadState::Running);
        store.update(running_task).await.unwrap();

        let report = QueueRunner::new(store.clone()).run_queued(1).await.unwrap();
        let still_queued = store.get(&queued.id).await.unwrap();

        assert_eq!(report.total_queued, 1);
        assert_eq!(report.started, 0);
        assert_eq!(still_queued.state, DownloadState::Queued);
        let _ = tokio::fs::remove_file(path).await;
    }

    #[tokio::test]
    async fn run_queue_recovers_stale_running_tasks_before_scheduling() {
        let path =
            std::env::temp_dir().join(format!("fluxdown-runner-{}.json", uuid::Uuid::new_v4()));
        let store = TaskStore::new(&path);
        let running = store
            .enqueue(DownloadRequest::new(
                "http://127.0.0.1:9/stale.bin",
                std::env::temp_dir(),
            ))
            .await
            .unwrap();
        store
            .enqueue(DownloadRequest::new(
                "unknown://example",
                std::env::temp_dir(),
            ))
            .await
            .unwrap();
        let mut running_task = running.clone();
        running_task.set_state(DownloadState::Running);
        running_task.updated_at_ms = running_task.updated_at_ms.saturating_sub(10 * 60 * 1000);
        store.update(running_task).await.unwrap();

        let report = QueueRunner::new(store.clone()).run_queued(1).await.unwrap();
        let recovered = store.get(&running.id).await.unwrap();

        assert_eq!(report.total_queued, 1);
        assert_eq!(report.started, 1);
        assert_eq!(report.failed, 1);
        assert_eq!(recovered.state, DownloadState::Paused);
        assert!(recovered.error.unwrap().contains("任务中断"));
        let _ = tokio::fs::remove_file(path).await;
    }

    #[tokio::test]
    async fn run_queue_limits_simultaneous_downloads() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let active = Arc::new(AtomicUsize::new(0));
        let max_active = Arc::new(AtomicUsize::new(0));
        let server_active = Arc::clone(&active);
        let server_max_active = Arc::clone(&max_active);
        let server = tokio::spawn(async move {
            for _ in 0..3 {
                let (mut stream, _) = listener.accept().await.unwrap();
                let active = Arc::clone(&server_active);
                let max_active = Arc::clone(&server_max_active);
                tokio::spawn(async move {
                    let current = active.fetch_add(1, Ordering::SeqCst) + 1;
                    max_active.fetch_max(current, Ordering::SeqCst);

                    let mut buffer = [0; 1024];
                    let _ = stream.read(&mut buffer).await;
                    let chunk = vec![b'q'; 4096];
                    let chunks = 10;
                    let response = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        chunk.len() * chunks
                    );
                    stream.write_all(response.as_bytes()).await.unwrap();
                    // 作者: long
                    // 分片之间留一点时间，保证测试能观察到真实的并发窗口，而不是三个小文件瞬间串行完成。
                    for index in 0..chunks {
                        if index + 1 == chunks {
                            active.fetch_sub(1, Ordering::SeqCst);
                        }
                        if stream.write_all(&chunk).await.is_err() {
                            break;
                        }
                        let _ = stream.flush().await;
                        tokio::time::sleep(Duration::from_millis(20)).await;
                    }
                });
            }
        });

        let temp_dir = tempfile::tempdir().unwrap();
        let output_dir = temp_dir.path().join("downloads");
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        for index in 0..3 {
            let mut request =
                DownloadRequest::new(format!("http://{address}/file-{index}.bin"), &output_dir);
            request.file_name = Some(format!("file-{index}.bin"));
            store.enqueue(request).await.unwrap();
        }

        let report = QueueRunner::new(store.clone())
            .run_queued_with_options(
                2,
                QueueRunnerOptions {
                    download: DownloadOptions::new(1, None),
                    include_task_reports: false,
                    ..Default::default()
                },
            )
            .await
            .unwrap();
        let tasks = store.list().await.unwrap();

        assert_eq!(report.total_queued, 3);
        assert_eq!(report.started, 3);
        assert_eq!(report.finished, 3);
        assert_eq!(report.failed, 0);
        assert!(report.tasks.is_empty());
        assert_eq!(max_active.load(Ordering::SeqCst), 2);
        assert!(
            tasks
                .iter()
                .all(|task| task.state == DownloadState::Finished)
        );
        server.await.unwrap();
    }

    #[tokio::test]
    async fn run_queue_starts_task_added_while_another_task_is_running() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let (release, held) = tokio::sync::watch::channel(false);
        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut held = held.clone();
                tokio::spawn(async move {
                    let mut request = [0; 1024];
                    let _ = stream.read(&mut request).await;
                    let payload = vec![b'd'; 64 * 1024];
                    let response = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        payload.len()
                    );
                    stream.write_all(response.as_bytes()).await.unwrap();
                    stream.write_all(&payload[..4096]).await.unwrap();
                    // 作者: long。保持首个任务未完成，验证新增任务填补空槽，不用短睡眠与并行磁盘测试竞争。
                    held.wait_for(|released| *released).await.unwrap();
                    let _ = stream.write_all(&payload[4096..]).await;
                });
            }
        });

        let temp_dir = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let first = store
            .enqueue(DownloadRequest::new(
                format!("http://{address}/first.bin"),
                temp_dir.path(),
            ))
            .await
            .unwrap();
        let runner = QueueRunner::new(store.clone());
        let run = tokio::spawn(async move {
            runner
                .run_queued_with_options(
                    2,
                    QueueRunnerOptions {
                        download: DownloadOptions::new(1, None),
                        ..Default::default()
                    },
                )
                .await
                .unwrap()
        });
        for _ in 0..50 {
            if store.get(&first.id).await.unwrap().state == DownloadState::Running {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
        let second = store
            .enqueue(DownloadRequest::new(
                format!("http://{address}/second.bin"),
                temp_dir.path(),
            ))
            .await
            .unwrap();

        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                if store.get(&second.id).await.unwrap().state == DownloadState::Running {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("new task should fill the spare concurrency slot");
        assert_eq!(
            store.get(&first.id).await.unwrap().state,
            DownloadState::Running
        );
        release.send(true).unwrap();
        let report = run.await.unwrap();
        assert_eq!(report.started, 2);
        assert_eq!(report.finished, 2);
        server.await.unwrap();
    }

    #[tokio::test]
    async fn scoped_queue_waits_for_capacity_without_starting_unselected_tasks() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let (entered, received) = tokio::sync::oneshot::channel();
        let (release, released) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut request = [0; 1024];
            stream.read(&mut request).await.unwrap();
            stream
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nA")
                .await
                .unwrap();
            entered.send(()).unwrap();
            released.await.unwrap();
            stream.write_all(b"BCD").await.unwrap();
            let (mut stream, _) = listener.accept().await.unwrap();
            stream.read(&mut request).await.unwrap();
            stream
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nEFGH")
                .await
                .unwrap();
        });
        let directory = tempfile::tempdir().unwrap();
        let store = TaskStore::new(directory.path().join("queue.json"));
        let mut tasks = Vec::new();
        for name in ["a", "b", "unselected"] {
            tasks.push(
                store
                    .enqueue(DownloadRequest::new(
                        format!("http://{address}/{name}"),
                        directory.path(),
                    ))
                    .await
                    .unwrap(),
            );
        }
        let run_scope = |id: String| {
            let runner = QueueRunner::new(store.clone());
            tokio::spawn(async move {
                runner
                    .run_queued_with_options(
                        1,
                        QueueRunnerOptions {
                            task_ids: Some([id].into_iter().collect()),
                            wait_for_capacity: true,
                            download: DownloadOptions::new(1, None),
                            ..Default::default()
                        },
                    )
                    .await
                    .unwrap()
            })
        };
        let first = run_scope(tasks[0].id.clone());
        received.await.unwrap();
        let second = run_scope(tasks[1].id.clone());
        // 作者: long。第二个选中范围不能因槽位已满就提前返回；它也不能顺带执行范围外任务。
        tokio::time::sleep(Duration::from_millis(350)).await;
        assert!(!second.is_finished());
        release.send(()).unwrap();
        assert_eq!(first.await.unwrap().finished, 1);
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(5), second)
                .await
                .unwrap()
                .unwrap()
                .finished,
            1
        );
        assert_eq!(
            store.get(&tasks[2].id).await.unwrap().state,
            DownloadState::Queued
        );
        let empty = QueueRunner::new(store.clone())
            .run_queued_with_options(
                1,
                QueueRunnerOptions {
                    task_ids: Some(HashSet::new()),
                    wait_for_capacity: true,
                    ..Default::default()
                },
            )
            .await
            .unwrap();
        assert_eq!(empty.started, 0);
        assert_eq!(
            store.get(&tasks[2].id).await.unwrap().state,
            DownloadState::Queued
        );
        server.await.unwrap();
    }

    #[tokio::test]
    async fn competing_runners_download_a_task_only_once() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let source = format!("http://{}/single.bin", listener.local_addr().unwrap());
        let hits = Arc::new(AtomicUsize::new(0));
        let server_hits = hits.clone();
        let server = tokio::spawn(async move {
            loop {
                let (mut stream, _) = listener.accept().await.unwrap();
                server_hits.fetch_add(1, Ordering::SeqCst);
                tokio::spawn(async move {
                    let mut request = [0; 1024];
                    let _ = stream.read(&mut request).await;
                    tokio::time::sleep(Duration::from_millis(150)).await;
                    let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\ndata").await;
                });
            }
        });
        let temp = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new(source, temp.path()))
            .await
            .unwrap();
        let first = QueueRunner::new(store.clone());
        let second = QueueRunner::new(TaskStore::new(store.path()));
        let options = QueueRunnerOptions {
            download: DownloadOptions::new(1, None),
            ..Default::default()
        };
        let (a, b) = tokio::join!(
            first.run_task_with_options(&task.id, options.clone()),
            second.run_task_with_options(&task.id, options)
        );
        assert_eq!(
            usize::from(a.unwrap().summary.is_some()) + usize::from(b.unwrap().summary.is_some()),
            1
        );
        assert_eq!(hits.load(Ordering::SeqCst), 1);
        assert_eq!(
            store.get(&task.id).await.unwrap().state,
            DownloadState::Finished
        );
        assert_eq!(
            tokio::fs::read(temp.path().join("single.bin"))
                .await
                .unwrap(),
            b"data"
        );
        server.abort();
    }

    #[tokio::test]
    async fn retry_waits_for_capacity_and_stops_when_user_pauses() {
        let temp = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp.path().join("queue.json"));
        let failed = store
            .enqueue(DownloadRequest::new(
                "https://example.test/retry",
                temp.path(),
            ))
            .await
            .unwrap();
        let failed = store
            .set_state(&failed.id, DownloadState::Failed)
            .await
            .unwrap();
        let busy = store
            .enqueue(DownloadRequest::new(
                "https://example.test/busy",
                temp.path(),
            ))
            .await
            .unwrap();
        store
            .set_state(&busy.id, DownloadState::Running)
            .await
            .unwrap();
        let wait_store = store.clone();
        let expected = failed.clone();
        let mut run = tokio::spawn(async move {
            claim_attempt(
                &wait_store,
                &expected,
                false,
                Some(1),
                true,
                &CancelToken::default(),
            )
            .await
        });
        assert!(
            tokio::time::timeout(Duration::from_millis(150), &mut run)
                .await
                .is_err()
        );
        store
            .set_state(&busy.id, DownloadState::Finished)
            .await
            .unwrap();
        assert!(
            tokio::time::timeout(Duration::from_secs(1), run)
                .await
                .unwrap()
                .unwrap()
                .unwrap()
                .is_some()
        );
        let failed = store
            .set_state(&failed.id, DownloadState::Failed)
            .await
            .unwrap();
        store
            .set_state(&busy.id, DownloadState::Running)
            .await
            .unwrap();
        let wait_store = store.clone();
        let expected = failed.clone();
        let mut run = tokio::spawn(async move {
            claim_attempt(
                &wait_store,
                &expected,
                false,
                Some(1),
                true,
                &CancelToken::default(),
            )
            .await
        });
        assert!(
            tokio::time::timeout(Duration::from_millis(150), &mut run)
                .await
                .is_err()
        );
        store
            .set_state(&failed.id, DownloadState::Paused)
            .await
            .unwrap();
        assert!(
            tokio::time::timeout(Duration::from_secs(1), run)
                .await
                .unwrap()
                .unwrap()
                .unwrap()
                .is_none()
        );
    }

    #[tokio::test]
    async fn active_execution_lock_rejects_another_start() {
        let temp = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new(
                "http://127.0.0.1:1/locked.bin",
                temp.path(),
            ))
            .await
            .unwrap();
        let _execution = store.try_lock_task(&task.id).await.unwrap().unwrap();
        let duplicate = QueueRunner::new(store.clone())
            .run_task(&task.id)
            .await
            .unwrap();
        assert!(duplicate.summary.is_none());
        assert_eq!(duplicate.task.state, DownloadState::Queued);
        assert!(!temp.path().join("locked.bin").exists());
    }

    #[tokio::test]
    async fn rapid_pause_and_resume_keeps_task_queued_until_old_transfer_exits() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let source = format!("http://{}/resume.bin", listener.local_addr().unwrap());
        let hits = Arc::new(AtomicUsize::new(0));
        let server_hits = hits.clone();
        let (sending, sent) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let mut sending = Some(sending);
            loop {
                let (mut stream, _) = listener.accept().await.unwrap();
                let index = server_hits.fetch_add(1, Ordering::SeqCst);
                let mut request = [0; 1024];
                let _ = stream.read(&mut request).await;
                let _ = stream
                    .write_all(
                        b"HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\n1234",
                    )
                    .await;
                if index == 0 {
                    sending.take().unwrap().send(()).unwrap();
                    tokio::time::sleep(Duration::from_millis(500)).await;
                }
                let _ = stream.write_all(b"5678").await;
            }
        });
        let temp = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new(source, temp.path()))
            .await
            .unwrap();
        let runner = QueueRunner::new(store.clone());
        let run = tokio::spawn(async move {
            runner
                .run_queued_with_options(
                    1,
                    QueueRunnerOptions {
                        download: DownloadOptions::new(1, None),
                        ..Default::default()
                    },
                )
                .await
        });
        tokio::time::timeout(Duration::from_secs(3), sent)
            .await
            .unwrap()
            .unwrap();
        store
            .set_state(&task.id, DownloadState::Paused)
            .await
            .unwrap();
        store
            .set_state(&task.id, DownloadState::Queued)
            .await
            .unwrap();
        // 作者: long
        // 第二个入口可能在旧执行释放锁前或之后到达；两种调度都只能完成一次恢复，
        // 锁持有期间拒绝启动由独立用例确定性验证，不能假设取消一定耗时 500ms。
        let duplicate = QueueRunner::new(store.clone())
            .run_task(&task.id)
            .await
            .unwrap();
        let report = tokio::time::timeout(Duration::from_secs(5), run)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(
            report.finished + usize::from(duplicate.summary.is_some()),
            1
        );
        assert_eq!(hits.load(Ordering::SeqCst), 2);
        assert_eq!(
            store.get(&task.id).await.unwrap().state,
            DownloadState::Finished
        );
        assert_eq!(
            tokio::fs::read(temp.path().join("resume.bin"))
                .await
                .unwrap(),
            b"12345678"
        );
        server.abort();
    }

    #[tokio::test]
    async fn marks_unsupported_task_failed() {
        let path =
            std::env::temp_dir().join(format!("fluxdown-runner-{}.json", uuid::Uuid::new_v4()));
        let store = TaskStore::new(&path);
        store
            .enqueue(DownloadRequest::new(
                "unknown://example",
                std::env::temp_dir(),
            ))
            .await
            .unwrap();

        let report = QueueRunner::new(store.clone()).run_queued(1).await.unwrap();
        assert_eq!(report.total_queued, 1);
        assert_eq!(report.failed, 1);
        assert_eq!(store.list().await.unwrap()[0].state, DownloadState::Failed);
        let _ = tokio::fs::remove_file(path).await;
    }

    #[tokio::test]
    async fn does_not_retry_http_authentication_failure() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let requests = Arc::new(AtomicUsize::new(0));
        let server_requests = Arc::clone(&requests);
        let server = tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    return;
                };
                server_requests.fetch_add(1, Ordering::SeqCst);
                let mut buffer = [0; 1024];
                let _ = stream.read(&mut buffer).await;
                let response =
                    b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                let _ = stream.write_all(response).await;
            }
        });

        let temp_dir = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new(
                format!("http://{address}/private.bin"),
                temp_dir.path().join("downloads"),
            ))
            .await
            .unwrap();

        let report = QueueRunner::new(store)
            .run_task_with_options(
                &task.id,
                QueueRunnerOptions {
                    retry_attempts: 3,
                    download: DownloadOptions::new(1, None),
                    ..Default::default()
                },
            )
            .await
            .unwrap();

        assert_eq!(requests.load(Ordering::SeqCst), 1);
        assert_eq!(report.task.state, DownloadState::Failed);
        assert!(
            report
                .task
                .error
                .as_deref()
                .is_some_and(|error| error.contains("认证失败"))
        );
        assert!(report.summary.is_none());
        server.abort();
    }

    #[tokio::test]
    async fn retries_temporary_http_server_failure() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let requests = Arc::new(AtomicUsize::new(0));
        let server_requests = Arc::clone(&requests);
        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let (mut stream, _) = listener.accept().await.unwrap();
                let request_index = server_requests.fetch_add(1, Ordering::SeqCst);
                let mut buffer = [0; 1024];
                let _ = stream.read(&mut buffer).await;
                if request_index == 0 {
                    let response = b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                    stream.write_all(response).await.unwrap();
                } else {
                    let payload = b"recovered after retry";
                    let response = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        payload.len()
                    );
                    stream.write_all(response.as_bytes()).await.unwrap();
                    stream.write_all(payload).await.unwrap();
                }
            }
        });

        let temp_dir = tempfile::tempdir().unwrap();
        let output_dir = temp_dir.path().join("downloads");
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let mut request = DownloadRequest::new(format!("http://{address}/retry.bin"), &output_dir);
        request.file_name = Some("retry.bin".to_string());
        let task = store.enqueue(request).await.unwrap();

        let report = QueueRunner::new(store)
            .run_task_with_options(
                &task.id,
                QueueRunnerOptions {
                    retry_attempts: 1,
                    ..Default::default()
                },
            )
            .await
            .unwrap();

        assert_eq!(requests.load(Ordering::SeqCst), 2);
        assert_eq!(report.task.state, DownloadState::Finished);
        assert!(report.task.error.is_none());
        assert_eq!(
            tokio::fs::read(output_dir.join("retry.bin")).await.unwrap(),
            b"recovered after retry"
        );
        server.await.unwrap();
    }

    #[tokio::test]
    async fn run_task_persists_progress_and_respects_pause() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut buffer = [0; 1024];
            let _ = stream.read(&mut buffer).await;

            let chunk = vec![b'x'; 8192];
            let chunks = 80;
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                chunk.len() * chunks
            );
            stream.write_all(response.as_bytes()).await.unwrap();
            for _ in 0..chunks {
                if stream.write_all(&chunk).await.is_err() {
                    break;
                }
                let _ = stream.flush().await;
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        });

        let temp_dir = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new(
                format!("http://{address}/slow.bin"),
                temp_dir.path().join("downloads"),
            ))
            .await
            .unwrap();

        let runner = QueueRunner::new(store.clone());
        let task_id = task.id.clone();
        let run = tokio::spawn(async move {
            runner
                .run_task_with_options(
                    &task_id,
                    QueueRunnerOptions {
                        download: DownloadOptions::new(1, None),
                        ..Default::default()
                    },
                )
                .await
                .unwrap()
        });

        wait_for_progress(&store, &task.id).await;
        assert!(
            store
                .get(&task.id)
                .await
                .unwrap()
                .current_speed_bytes_per_second
                > 0
        );
        store
            .set_state(&task.id, DownloadState::Paused)
            .await
            .unwrap();

        let report = tokio::time::timeout(Duration::from_secs(5), run)
            .await
            .unwrap()
            .unwrap();

        assert_eq!(report.task.state, DownloadState::Paused);
        assert!(report.task.downloaded_bytes > 0);
        assert_eq!(report.task.current_speed_bytes_per_second, 0);
        assert!(report.task.started_at_ms.is_some());
        assert_eq!(report.task.finished_at_ms, None);
        assert!(report.summary.is_none());

        server.abort();
    }

    #[tokio::test]
    async fn restart_existing_removes_old_output_before_download() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut buffer = [0; 1024];
            let read = stream.read(&mut buffer).await.unwrap();
            let request = String::from_utf8_lossy(&buffer[..read]);
            assert!(!request.to_ascii_lowercase().contains("range:"));

            let payload = b"fresh restart payload";
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                payload.len()
            );
            stream.write_all(response.as_bytes()).await.unwrap();
            stream.write_all(payload).await.unwrap();
        });

        let temp_dir = tempfile::tempdir().unwrap();
        let output_dir = temp_dir.path().join("downloads");
        tokio::fs::create_dir_all(&output_dir).await.unwrap();
        tokio::fs::write(output_dir.join("file.bin"), b"stale complete file")
            .await
            .unwrap();
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let mut request = DownloadRequest::new(format!("http://{address}/file.bin"), &output_dir);
        request.file_name = Some("file.bin".to_string());
        let task = store.enqueue(request).await.unwrap();
        {
            use sha2::{Digest, Sha256};
            tokio::fs::write(
                output_dir.join(".file.bin.fluxdown-owner"),
                format!(
                    "{:x}",
                    Sha256::digest(format!("{}\n{}", task.id, task.source))
                ),
            )
            .await
            .unwrap();
        }

        let report = QueueRunner::new(store)
            .run_task_with_options(
                &task.id,
                QueueRunnerOptions {
                    restart_existing: true,
                    download: DownloadOptions::new(1, None),
                    ..Default::default()
                },
            )
            .await
            .unwrap();

        assert_eq!(report.task.state, DownloadState::Finished);
        assert!(report.task.started_at_ms.is_some());
        assert!(report.task.finished_at_ms >= report.task.started_at_ms);
        assert_eq!(
            tokio::fs::read(output_dir.join("file.bin")).await.unwrap(),
            b"fresh restart payload"
        );
        server.await.unwrap();
    }

    #[tokio::test]
    async fn start_finished_task_without_restart_is_noop() {
        let temp_dir = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new(
                "http://127.0.0.1:9/finished.bin",
                temp_dir.path().join("downloads"),
            ))
            .await
            .unwrap();
        let mut finished = task.clone();
        finished.set_state(DownloadState::Finished);
        finished.set_progress(100, Some(100));
        store.update(finished.clone()).await.unwrap();

        let report = QueueRunner::new(store.clone())
            .run_task_with_options(&task.id, QueueRunnerOptions::default())
            .await
            .unwrap();
        let persisted = store.get(&task.id).await.unwrap();

        assert!(report.summary.is_none());
        assert_eq!(report.task.state, DownloadState::Finished);
        assert_eq!(persisted.state, DownloadState::Finished);
        assert_eq!(persisted.downloaded_bytes, 100);
    }

    #[tokio::test]
    async fn start_handed_off_task_without_restart_is_noop() {
        let temp_dir = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new(
                "ed2k://|file|example.iso|123|ABCDEF|/",
                temp_dir.path().join("downloads"),
            ))
            .await
            .unwrap();
        let mut handed_off = task.clone();
        handed_off.mark_handed_off(crate::Backend::SystemHandoff);
        store.update(handed_off.clone()).await.unwrap();

        let report = QueueRunner::new(store.clone())
            .run_task_with_options(&task.id, QueueRunnerOptions::default())
            .await
            .unwrap();
        let persisted = store.get(&task.id).await.unwrap();

        assert!(report.summary.is_none());
        assert_eq!(report.task.state, DownloadState::HandedOff);
        assert_eq!(
            report.task.handoff_backend,
            Some(crate::Backend::SystemHandoff)
        );
        assert_eq!(persisted.state, DownloadState::HandedOff);
        assert_eq!(persisted.finished_at_ms, None);
    }

    #[tokio::test]
    async fn start_running_task_without_restart_is_noop() {
        let temp_dir = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new(
                "http://127.0.0.1:9/running.bin",
                temp_dir.path().join("downloads"),
            ))
            .await
            .unwrap();
        let mut running = task.clone();
        running.set_state(DownloadState::Running);
        store.update(running).await.unwrap();

        let report = QueueRunner::new(store.clone())
            .run_task_with_options(&task.id, QueueRunnerOptions::default())
            .await
            .unwrap();
        let persisted = store.get(&task.id).await.unwrap();

        assert!(report.summary.is_none());
        assert_eq!(report.task.state, DownloadState::Running);
        assert_eq!(persisted.state, DownloadState::Running);
    }

    #[tokio::test]
    async fn start_stale_running_task_recovers_before_running() {
        let temp_dir = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new("unknown://example", temp_dir.path()))
            .await
            .unwrap();
        let mut running = task.clone();
        running.set_state(DownloadState::Running);
        running.updated_at_ms = running.updated_at_ms.saturating_sub(10 * 60 * 1000);
        store.update(running).await.unwrap();

        let report = QueueRunner::new(store.clone())
            .run_task_with_options(&task.id, QueueRunnerOptions::default())
            .await
            .unwrap();
        let persisted = store.get(&task.id).await.unwrap();

        assert!(report.summary.is_none());
        assert_eq!(report.task.state, DownloadState::Failed);
        assert_eq!(persisted.state, DownloadState::Failed);
    }

    async fn wait_for_progress(store: &TaskStore, task_id: &str) {
        for _ in 0..50 {
            let task = store.get(task_id).await.unwrap();
            if task.state == DownloadState::Running
                && task.downloaded_bytes > 0
                && task.current_speed_bytes_per_second > 0
            {
                return;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        panic!("timed out waiting for stored progress");
    }
}
