use crate::{DownloadRequest, DownloadState, DownloadTask};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::io::Write;
#[cfg(target_os = "android")]
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock};
use std::time::Duration;
use tempfile::NamedTempFile;
use thiserror::Error;
use tokio::fs;
use tokio::sync::Mutex;

mod batch;
mod editing;
mod maintenance;
mod restore;
pub(crate) use batch::ProgressUpdate;
pub use editing::TaskEdit;
pub use maintenance::QueueBackup;

static TASK_STORE_WRITE_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));
static STORE_READ_CACHE: LazyLock<Mutex<VecDeque<(PathBuf, Arc<StoreSnapshot>)>>> =
    LazyLock::new(|| Mutex::new(VecDeque::new()));
const MAX_CACHED_STORES: usize = 4;
const MAX_CACHED_JSON_BYTES: usize = 16 * 1024 * 1024;
static INTERRUPTED_RUNS: LazyLock<std::sync::Mutex<HashSet<(PathBuf, String)>>> =
    LazyLock::new(|| std::sync::Mutex::new(HashSet::new()));

struct StoreSnapshot {
    bytes: Vec<u8>,
    cursor: String,
    file: TaskStoreFile,
    indices: HashMap<String, usize>,
}

/// 当前 Rust canonical 队列文件格式版本；v1 只缺少 tombstone 字段，仍兼容读取。
pub const TASK_STORE_SCHEMA_VERSION: u32 = 2;

#[derive(Debug, Error)]
pub enum TaskStoreError {
    #[error("task `{0}` was not found")]
    NotFound(String),
    #[error("任务 ID 重复，拒绝创建重复下载：{0}")]
    DuplicateId(String),
    #[error("任务队列存储失败，请检查应用数据目录的剩余空间和写入权限：{0}")]
    Io(#[from] std::io::Error),
    #[error("任务队列数据损坏，无法读取：{0}")]
    Json(#[from] serde_json::Error),
    #[error("任务队列格式版本 {0} 高于当前支持版本 {TASK_STORE_SCHEMA_VERSION}")]
    UnsupportedSchemaVersion(u32),
}

#[derive(Debug, Clone)]
pub struct TaskStore {
    path: PathBuf,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct TaskStoreFile {
    #[serde(default = "default_schema_version")]
    schema_version: u32,
    tasks: Vec<DownloadTask>,
    /// 删除时间戳用于阻止迟到的 native 运行句柄把已删除任务重新写回队列。
    #[serde(default)]
    deleted_task_ids: BTreeMap<String, u128>,
}

impl Default for TaskStoreFile {
    fn default() -> Self {
        Self {
            schema_version: TASK_STORE_SCHEMA_VERSION,
            tasks: Vec::new(),
            deleted_task_ids: BTreeMap::new(),
        }
    }
}

fn default_schema_version() -> u32 {
    TASK_STORE_SCHEMA_VERSION
}

impl TaskStore {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self { path: path.into() }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub(crate) fn note_interrupted_run(&self, id: &str) {
        // 作者: long。磁盘仍损坏时不能覆盖 JSON；记录本进程已停止的任务，恢复读取后无需再等五分钟。
        INTERRUPTED_RUNS
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .insert((self.path.clone(), id.to_owned()));
    }

    pub async fn list(&self) -> Result<Vec<DownloadTask>, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        Ok(self.read_snapshot().await?.file.tasks.clone())
    }

    pub async fn delta(
        &self,
        base: Option<&str>,
        cache: &mut crate::QueueSnapshotCache,
    ) -> Result<crate::QueueDelta, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let snapshot = if let Some(path) = self.readable_path()? {
            let bytes = fs::read(&path).await?;
            let mut digest = None;
            if bytes.len() > MAX_CACHED_JSON_BYTES {
                // 作者: long。大队列不常驻内存；校验本轮实际字节与上次已解析内容一致后，才跳过解析。
                let identity = store_bytes_cursor(&bytes);
                if let Some(delta) = cache.unchanged(base, Some(&identity)) {
                    return Ok(delta);
                }
                digest = Some(identity);
            }
            parse_store_bytes(&path, bytes, digest).await?
        } else {
            Arc::new(StoreSnapshot::empty())
        };
        Ok(cache.diff_snapshot(base, &snapshot.file.tasks, Some(&snapshot.cursor))?)
    }

    pub async fn scheduling_snapshot(
        &self,
    ) -> Result<Vec<(String, DownloadState)>, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        // 作者: long。调度只依赖 ID/状态，不能每 250ms 复制所有历史任务的 Torrent 文件清单。
        let snapshot = self.read_snapshot().await?;
        let mut tasks = snapshot
            .file
            .tasks
            .iter()
            .filter(|task| task.ready_to_queue_run())
            .collect::<Vec<_>>();
        // 作者: long。默认先进先出，等待每半小时提升一级（最高高优先级），避免持续新增饿死旧任务。
        let now = now_ms();
        tasks.sort_by_key(|task| {
            let priority = task.effective_queue_priority(now);
            (
                -priority,
                if task.queue_order == 0 {
                    task.created_at_ms.min(i64::MAX as u128) as i64
                } else {
                    task.queue_order
                },
                task.created_at_ms,
                &task.id,
            )
        });
        Ok(tasks
            .into_iter()
            // 作者: long。只有待领取任务需要优先级排序；其余状态仍供并发计数和兼容读者使用，不参与历史任务排序。
            .chain(
                snapshot
                    .file
                    .tasks
                    .iter()
                    .filter(|task| task.state != DownloadState::Queued),
            )
            .map(|task| (task.id.clone(), task.state))
            .collect())
    }

    pub async fn state(&self, id: &str) -> Result<DownloadState, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let snapshot = self.read_snapshot().await?;
        snapshot
            .indices
            .get(id)
            .map(|index| snapshot.file.tasks[*index].state)
            .ok_or_else(|| TaskStoreError::NotFound(id.to_string()))
    }

    pub(crate) async fn states(&self) -> Result<HashMap<String, DownloadState>, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let snapshot = self.read_snapshot().await?;
        Ok(snapshot
            .file
            .tasks
            .iter()
            .map(|task| (task.id.clone(), task.state))
            .collect())
    }

    pub async fn enqueue(&self, request: DownloadRequest) -> Result<DownloadTask, TaskStoreError> {
        if request.output_owner.is_some() {
            return Err(std::io::Error::other("新任务不能指定已有文件归属").into());
        }
        if request
            .scheduled_at_ms
            .is_some_and(|at| u128::from(at) <= now_ms() || at > 253402300799000)
        {
            return Err(std::io::Error::other("预约时间必须晚于当前时间").into());
        }
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let task = DownloadTask::from_request(request);
        if file.tasks.iter().any(|existing| existing.id == task.id) {
            return Err(TaskStoreError::DuplicateId(task.id));
        }
        file.tasks.insert(0, task.clone());
        self.write_file(&file).await?;
        Ok(task)
    }

    pub async fn upsert(&self, task: DownloadTask) -> Result<DownloadTask, TaskStoreError> {
        Ok(self.upsert_many(vec![task]).await?.remove(0))
    }

    pub async fn upsert_many(
        &self,
        tasks: Vec<DownloadTask>,
    ) -> Result<Vec<DownloadTask>, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let mut indices = file
            .tasks
            .iter()
            .enumerate()
            .map(|(index, task)| (task.id.clone(), index))
            .collect::<std::collections::HashMap<_, _>>();
        let mut seen = std::collections::HashSet::new();
        let mut results = Vec::with_capacity(tasks.len());
        let mut changed = false;
        // 作者: long。一次迁移或保存只解析、锁定和写入队列一次；按 ID 索引避免每个任务重写完整 JSON。
        for mut task in tasks {
            if !seen.insert(task.id.clone()) {
                return Err(TaskStoreError::DuplicateId(task.id));
            }
            // 作者: long
            // 迟到的运行句柄可能携带删除前的旧快照；只有明确晚于 tombstone 的新任务才允许复用同一 ID。
            if let Some(deleted_at) = file.deleted_task_ids.get(&task.id).copied() {
                if task.updated_at_ms <= deleted_at {
                    results.push(task);
                    continue;
                }
                file.deleted_task_ids.remove(&task.id);
            }
            if let Some(index) = indices.get(&task.id).copied() {
                let existing = &mut file.tasks[index];
                // 作者: long
                // Flutter 轮询和 Rust 下载线程可能同时回写同一任务；旧快照只能被丢弃，
                // 否则 queued/paused 会覆盖刚落盘的 running/finished，进度线程会误判为取消。
                if task.updated_at_ms <= existing.updated_at_ms
                    || task.revision != existing.revision
                {
                    results.push(existing.clone());
                    continue;
                }
                task.revision = existing.revision.saturating_add(1);
                if task.queued_at_ms.is_none() {
                    task.queued_at_ms = if task.state == DownloadState::Queued
                        && existing.state != DownloadState::Queued
                    {
                        Some(task.updated_at_ms)
                    } else {
                        existing.queued_at_ms.or(Some(existing.updated_at_ms))
                    };
                }
                // 作者: long。旧移动端投影没有产物定位字段，普通进度回写不能抹掉核心确认的路径；重置由 reset 命令清除。
                if task.completed_output_path.is_none() && !task.restart_pending {
                    task.completed_output_path = existing.completed_output_path.clone();
                }
                // 作者: long。旧客户端投影缺少编辑/预约字段，普通进度回写不能解除文件归属或提前启动预约。
                task.output_owner = existing.output_owner.clone().or(task.output_owner);
                task.scheduled_at_ms = existing.scheduled_at_ms.or(task.scheduled_at_ms);
                if matches!(task.state, DownloadState::Queued | DownloadState::Paused) {
                    task.restart_pending |= existing.restart_pending;
                }
                *existing = task.clone();
            } else {
                indices.insert(task.id.clone(), file.tasks.len());
                file.tasks.push(task.clone());
            }
            changed = true;
            results.push(task);
        }
        if changed {
            self.write_file(&file).await?;
        }
        Ok(results)
    }

    pub async fn update(&self, task: DownloadTask) -> Result<DownloadTask, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let Some(existing) = file
            .tasks
            .iter_mut()
            .find(|candidate| candidate.id == task.id)
        else {
            return Err(TaskStoreError::NotFound(task.id));
        };
        *existing = task.clone();
        self.write_file(&file).await?;
        Ok(task)
    }

    pub(crate) async fn try_lock_task(
        &self,
        id: &str,
    ) -> Result<Option<std::fs::File>, TaskStoreError> {
        reject_store_symlink(&self.path)?;
        use sha2::{Digest, Sha256};
        // 作者: long
        // 执行锁贯穿下载、暂停收尾和自动重试；即使任务已被重新排队，也不能让另一个
        // CLI/桌面/FFI 句柄在旧传输退出前同时写同一个输出文件。摘要避免任务 ID 形成路径。
        let mut path = self.path.as_os_str().to_os_string();
        path.push(format!(".task-{:x}.lock", Sha256::digest(id.as_bytes())));
        Ok(tokio::task::spawn_blocking(move || -> std::io::Result<_> {
            let path = PathBuf::from(path);
            if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
                std::fs::create_dir_all(parent)?;
            }
            let file = std::fs::OpenOptions::new()
                .read(true)
                .write(true)
                .create(true)
                .truncate(false)
                .open(path)?;
            if try_lock_store_file(&file)? {
                Ok(Some(file))
            } else {
                Ok(None)
            }
        })
        .await
        .map_err(|error| std::io::Error::other(error.to_string()))??)
    }

    pub(crate) async fn claim_task(
        &self,
        expected: &DownloadTask,
        restart: bool,
        concurrency: Option<usize>,
    ) -> Result<Option<DownloadTask>, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        // 作者: long
        // 在同一次跨进程锁内核对状态、并发槽位并标记运行，避免多个调度器同时领取
        // 同一任务或分别看到空闲槽位后突破并发上限；扫描后用户暂停的任务也不能被启动。
        if concurrency.is_some_and(|limit| {
            file.tasks
                .iter()
                .filter(|task| task.state == DownloadState::Running)
                .count()
                >= limit
        }) {
            if let Some(task) = file.tasks.iter_mut().find(|task| {
                task.id == expected.id
                    && task.state == expected.state
                    && task.updated_at_ms == expected.updated_at_ms
                    && task.state == DownloadState::Paused
            }) {
                // 作者: long。并发点击可能在界面检查后占满槽位，此时仍将手动继续留在队列等待。
                task.set_state(DownloadState::Queued);
                self.write_file(&file).await?;
            }
            return Ok(None);
        }
        let Some(task) = file.tasks.iter_mut().find(|task| task.id == expected.id) else {
            return Ok(None);
        };
        if task.state == DownloadState::Running
            || task.state != expected.state
            || task.updated_at_ms != expected.updated_at_ms
            || task
                .scheduled_at_ms
                .is_some_and(|at| u128::from(at) > now_ms())
        {
            return Ok(None);
        }
        if restart {
            task.reset_for_restart();
            task.restart_pending = true;
        }
        task.scheduled_at_ms = None;
        task.set_state(DownloadState::Running);
        let claimed = task.clone();
        self.write_file(&file).await?;
        Ok(Some(claimed))
    }

    pub(crate) async fn finish_attempt(
        &self,
        mut task: DownloadTask,
        paused_snapshot_time: Option<u128>,
    ) -> Result<DownloadTask, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let Some(current) = file.tasks.iter_mut().find(|current| current.id == task.id) else {
            return Err(TaskStoreError::NotFound(task.id));
        };
        // 作者: long
        // 暂停、继续或重置可能晚于下载结束却早于结果写回，不能把用户的新状态覆盖成完成或失败。
        // 仅允许未被后续操作修改的同一暂停快照补齐落盘字节，保留暂停状态和其他用户设置。
        if current.state == DownloadState::Paused
            && task.state == DownloadState::Paused
            && !current.restart_pending
            && paused_snapshot_time == Some(current.updated_at_ms)
        {
            current.set_progress(task.downloaded_bytes, task.total_bytes);
            let paused = current.clone();
            self.write_file(&file).await?;
            return Ok(paused);
        }
        if current.state != DownloadState::Running {
            return Ok(current.clone());
        }
        task.restart_pending &= current.restart_pending;
        // 作者: long。失败结果来自启动快照，必须保留进度协程最后落盘的字节，不能把断点显示退回零。
        if task.state == DownloadState::Failed {
            task.downloaded_bytes = current.downloaded_bytes;
            task.total_bytes = current.total_bytes;
        }
        // 作者: long。执行快照早于进度快照，终态必须从锁内最新版本递增，避免旧版本再次匹配 CAS。
        task.revision = current.revision.saturating_add(1);
        task.updated_at_ms = now_ms().max(current.updated_at_ms.saturating_add(1));
        *current = task.clone();
        self.write_file(&file).await?;
        Ok(task)
    }

    pub async fn set_state(
        &self,
        id: &str,
        state: DownloadState,
    ) -> Result<DownloadTask, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let Some(task) = file.tasks.iter_mut().find(|candidate| candidate.id == id) else {
            return Err(TaskStoreError::NotFound(id.to_string()));
        };
        if state == DownloadState::Queued {
            task.scheduled_at_ms = None;
        }
        task.set_state(state);
        let updated = task.clone();
        self.write_file(&file).await?;
        Ok(updated)
    }

    // 作者: long。允许状态检查与写入共享同一锁，过期的暂停/继续请求不能覆盖已完成任务。
    pub async fn transition(
        &self,
        id: &str,
        allowed: &[DownloadState],
        next: DownloadState,
    ) -> Result<DownloadTask, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let task = file
            .tasks
            .iter_mut()
            .find(|task| task.id == id)
            .ok_or_else(|| TaskStoreError::NotFound(id.into()))?;
        if !allowed.contains(&task.state) {
            return Ok(task.clone());
        }
        if next == DownloadState::Queued {
            task.scheduled_at_ms = None;
        }
        task.set_state(next);
        let updated = task.clone();
        self.write_file(&file).await?;
        Ok(updated)
    }

    pub async fn migrate_output_dir(
        &self,
        id: &str,
        expected: &Path,
        replacement: PathBuf,
    ) -> Result<DownloadTask, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let task = file
            .tasks
            .iter_mut()
            .find(|task| task.id == id)
            .ok_or_else(|| TaskStoreError::NotFound(id.into()))?;
        if task.output_dir != expected {
            return Ok(task.clone());
        }
        task.output_dir = replacement;
        task.revision = task.revision.saturating_add(1);
        task.updated_at_ms = now_ms().max(task.updated_at_ms.saturating_add(1));
        let updated = task.clone();
        self.write_file(&file).await?;
        Ok(updated)
    }

    pub async fn request_restart(&self, id: &str) -> Result<DownloadTask, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let task = file
            .tasks
            .iter_mut()
            .find(|task| task.id == id)
            .ok_or_else(|| TaskStoreError::NotFound(id.to_string()))?;
        // 作者: long。重下是入队意图而非立即删除，旧执行退出前和容量不足时都保留原文件。
        task.reset_for_restart();
        task.restart_pending = true;
        task.set_state(DownloadState::Queued);
        let task = task.clone();
        self.write_file(&file).await?;
        Ok(task)
    }

    pub async fn set_progress_if_running(
        &self,
        id: &str,
        downloaded_bytes: u64,
        total_bytes: Option<u64>,
        current_speed_bytes_per_second: u64,
    ) -> Result<Option<DownloadTask>, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let Some(task) = file.tasks.iter_mut().find(|candidate| candidate.id == id) else {
            return Err(TaskStoreError::NotFound(id.to_string()));
        };
        if task.state != DownloadState::Running {
            return Ok(None);
        }

        // 作者: long。引擎发送首个进度时已完成旧产物清理；此前失败或被杀进程仍保留重下意图。
        task.restart_pending = false;

        task.set_progress_with_speed(
            downloaded_bytes,
            total_bytes,
            current_speed_bytes_per_second,
        );
        let updated = task.clone();
        self.write_file(&file).await?;
        Ok(Some(updated))
    }

    pub async fn remove(&self, id: &str) -> Result<DownloadTask, TaskStoreError> {
        self.remove_many(&[id.to_string()])
            .await?
            .pop()
            .ok_or_else(|| TaskStoreError::NotFound(id.to_string()))
    }

    pub async fn get(&self, id: &str) -> Result<DownloadTask, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let snapshot = self.read_snapshot().await?;
        snapshot
            .indices
            .get(id)
            .map(|index| snapshot.file.tasks[*index].clone())
            .ok_or_else(|| TaskStoreError::NotFound(id.to_string()))
    }

    pub(crate) async fn queued_task(
        &self,
        id: &str,
    ) -> Result<Option<DownloadTask>, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let snapshot = self.read_snapshot().await?;
        // 作者: long。扫描后用户可能已经暂停/删除；只向领取锁传递仍在排队的快照，不能把新的暂停态当成启动授权。
        Ok(snapshot
            .indices
            .get(id)
            .map(|index| &snapshot.file.tasks[*index])
            .filter(|task| task.state == DownloadState::Queued)
            .cloned())
    }

    pub async fn recover_stale_running(
        &self,
        max_age: Duration,
    ) -> Result<Vec<DownloadTask>, TaskStoreError> {
        self.recover_running(Some(max_age)).await
    }

    pub async fn recover_interrupted_running(&self) -> Result<Vec<DownloadTask>, TaskStoreError> {
        self.recover_running(None).await
    }

    async fn recover_running(
        &self,
        minimum_age: Option<Duration>,
    ) -> Result<Vec<DownloadTask>, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let snapshot = self.read_snapshot().await?;
        let mut file = None;
        let now = now_ms();
        let mut recovered = Vec::new();
        let interrupted: HashSet<String> = INTERRUPTED_RUNS
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .iter()
            .filter(|(path, _)| path == &self.path)
            .map(|(_, id)| id.clone())
            .collect();

        for (index, task) in snapshot.file.tasks.iter().enumerate() {
            if task.state != DownloadState::Running {
                continue;
            }
            if !interrupted.contains(&task.id)
                && minimum_age.is_some_and(|minimum_age| {
                    now.saturating_sub(task.updated_at_ms) < minimum_age.as_millis()
                })
            {
                continue;
            }

            // 作者: long
            // 校验大种子等阶段可能暂时没有进度回调；仍持有执行锁的传输不是崩溃遗留任务。
            let Some(_execution_guard) = self.try_lock_task(&task.id).await? else {
                continue;
            };

            // 作者: long。普通刷新没有中断任务时只读共享快照，确认需要恢复后才复制整个队列。
            let file = file.get_or_insert_with(|| snapshot.file.clone());
            file.tasks[index].pause_after_interruption();
            recovered.push(file.tasks[index].clone());
        }

        if let Some(file) = file {
            self.write_file(&file).await?;
        }

        INTERRUPTED_RUNS
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .retain(|(path, id)| {
                path != &self.path
                    || (snapshot.indices.get(id).is_some_and(|index| {
                        snapshot.file.tasks[*index].state == DownloadState::Running
                    }) && !recovered.iter().any(|task| &task.id == id))
            });

        Ok(recovered)
    }

    async fn lock_for_write(&self) -> Result<std::fs::File, TaskStoreError> {
        reject_store_symlink(&self.path)?;
        let mut lock_path = self.path.as_os_str().to_os_string();
        lock_path.push(".lock");
        let lock_path = PathBuf::from(lock_path);
        // 作者: long
        // 原子替换只避免半截 JSON，不能防止多个 CLI 用旧快照覆盖彼此的增删改。
        // 锁定长期保留的旁路文件，避免 queue.json 被替换后锁仍落在旧文件上；退出进程自动释放锁。
        // 获取系统锁可能等待其他进程，放到阻塞线程池，避免阻塞下载和取消处理的异步执行器。
        let store_path = self.path.clone();
        let guard = tokio::task::spawn_blocking(move || -> std::io::Result<std::fs::File> {
            if let Some(parent) = lock_path
                .parent()
                .filter(|path| !path.as_os_str().is_empty())
            {
                std::fs::create_dir_all(parent)?;
            }
            let file = std::fs::OpenOptions::new()
                .read(true)
                .write(true)
                .create(true)
                .truncate(false)
                .open(lock_path)?;
            lock_store_file(&file)?;
            restore::recover_locked(&store_path)?;
            Ok(file)
        })
        .await
        .map_err(|error| std::io::Error::other(format!("task store lock failed: {error}")))??;
        Ok(guard)
    }

    async fn read_file(&self) -> Result<TaskStoreFile, TaskStoreError> {
        Ok(self.read_snapshot().await?.file.clone())
    }

    async fn read_snapshot(&self) -> Result<Arc<StoreSnapshot>, TaskStoreError> {
        match self.readable_path()? {
            Some(path) => parse_store_bytes(&path, fs::read(&path).await?, None).await,
            None => Ok(Arc::new(StoreSnapshot::empty())),
        }
    }

    fn readable_path(&self) -> Result<Option<PathBuf>, TaskStoreError> {
        reject_store_symlink(&self.path)?;
        if restore::journal_path(&self.path).exists() {
            return Err(std::io::Error::other("备份恢复事务尚未收尾，请重试恢复后读取队列").into());
        }
        if !self.path.exists() {
            if let Some(legacy_path) = legacy_default_store_path_for(&self.path)
                && legacy_path.exists()
            {
                return Ok(Some(legacy_path));
            }
            return Ok(None);
        }

        Ok(Some(self.path.clone()))
    }

    async fn write_file(&self, file: &TaskStoreFile) -> Result<(), TaskStoreError> {
        if let Some(parent) = self.path.parent() {
            fs::create_dir_all(parent).await?;
        }

        let bytes = serde_json::to_vec_pretty(file)?;
        let path = self.path.clone();
        tokio::task::spawn_blocking(move || persist_atomically(&path, &bytes))
            .await
            .map_err(|error| {
                std::io::Error::other(format!("task store write failed: {error}"))
            })??;
        Ok(())
    }
}

#[cfg(target_os = "android")]
fn lock_store_file(file: &std::fs::File) -> std::io::Result<()> {
    if android_lock_file(file, false)? {
        Ok(())
    } else {
        Err(std::io::ErrorKind::WouldBlock.into())
    }
}

#[cfg(not(target_os = "android"))]
fn lock_store_file(file: &std::fs::File) -> std::io::Result<()> {
    file.lock()
}

#[cfg(not(target_os = "android"))]
pub(crate) fn try_lock_store_file(file: &std::fs::File) -> std::io::Result<bool> {
    match file.try_lock() {
        Ok(()) => Ok(true),
        Err(std::fs::TryLockError::WouldBlock) => Ok(false),
        Err(std::fs::TryLockError::Error(error)) => Err(error),
    }
}

#[cfg(target_os = "android")]
pub(crate) fn try_lock_store_file(file: &std::fs::File) -> std::io::Result<bool> {
    android_lock_file(file, true)
}

#[cfg(target_os = "android")]
fn android_lock_file(file: &std::fs::File, nonblocking: bool) -> std::io::Result<bool> {
    let flags = libc::LOCK_EX | if nonblocking { libc::LOCK_NB } else { 0 };
    if unsafe { libc::flock(file.as_raw_fd(), flags) } == 0 {
        return Ok(true);
    }
    let mut error = std::io::Error::last_os_error();
    if matches!(error.raw_os_error(), Some(libc::ENOSYS | libc::EOPNOTSUPP)) {
        // 作者: long。Android 公共 FUSE 存储可能拒绝 flock；仅在明确不支持时转为 OFD 锁。
        // OFD 按打开的句柄互斥，同进程 Rust/Dart 也能相互排斥，不能退回按进程合并的普通 fcntl 锁。
        let lock = libc::flock {
            l_type: libc::F_WRLCK as _,
            l_whence: libc::SEEK_SET as _,
            l_start: 0,
            l_len: 0,
            l_pid: 0,
        };
        let command = if nonblocking {
            libc::F_OFD_SETLK
        } else {
            libc::F_OFD_SETLKW
        };
        if unsafe { libc::fcntl(file.as_raw_fd(), command, &lock) } == 0 {
            return Ok(true);
        }
        error = std::io::Error::last_os_error();
        if error.raw_os_error() == Some(libc::EACCES) {
            return Ok(false);
        }
    }
    if error.kind() == std::io::ErrorKind::WouldBlock {
        Ok(false)
    } else {
        Err(error)
    }
}

pub(crate) fn persist_atomically(path: &Path, bytes: &[u8]) -> Result<(), std::io::Error> {
    reject_store_symlink(path)?;
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    let mut temp_file = NamedTempFile::new_in(parent)?;
    temp_file.write_all(bytes)?;
    temp_file.flush()?;
    temp_file.as_file().sync_all()?;
    temp_file
        .persist(path)
        .map_err(|error| std::io::Error::new(error.error.kind(), error.error))?;
    Ok(())
}

fn reject_store_symlink(path: &Path) -> std::io::Result<()> {
    match std::fs::symlink_metadata(path) {
        Ok(metadata) => {
            // 作者: long。原子替换会替换链接本身；拒绝队列别名，防止同一任务静默分叉到两份 JSON。
            if metadata.file_type().is_symlink() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidInput,
                    "队列或检查点不能是符号链接，请使用真实文件路径",
                ));
            }
            #[cfg(windows)]
            {
                use std::os::windows::fs::MetadataExt;
                if metadata.file_attributes() & 0x400 != 0 {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidInput,
                        "队列或检查点不能是重解析链接",
                    ));
                }
            }
            Ok(())
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

fn now_ms() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_millis())
        .unwrap_or_default()
}

pub fn default_store_path() -> PathBuf {
    default_store_path_from_env(
        env_path("XDG_DATA_HOME"),
        env_home_path(),
        env_path("APPDATA"),
    )
}

impl StoreSnapshot {
    fn empty() -> Self {
        Self {
            bytes: Vec::new(),
            cursor: "empty".into(),
            file: TaskStoreFile::default(),
            indices: HashMap::new(),
        }
    }
}

fn store_bytes_cursor(bytes: &[u8]) -> String {
    // 作者: long。保持 SHA-256 游标契约不变，大队列轮询使用现有 TLS 依赖的优化摘要实现。
    use std::fmt::Write as _;
    let digest = ring::digest::digest(&ring::digest::SHA256, bytes);
    let mut cursor = String::with_capacity(64);
    for b in digest.as_ref() {
        write!(cursor, "{b:02x}").expect("writing to String");
    }
    cursor
}

async fn parse_store_bytes(
    path: &Path,
    bytes: Vec<u8>,
    digest: Option<String>,
) -> Result<Arc<StoreSnapshot>, TaskStoreError> {
    // 作者: long。mtime 和长度相同也可能是外部覆盖；每次核对实际字节，损坏/读取失败不能回退旧快照。
    // 缓存跨 TaskStore 实例复用，但限制队列数量和原始 JSON 总量，避免长期保留临时队列。
    let mut cache = STORE_READ_CACHE.lock().await;
    if let Some(index) = cache.iter().position(|(key, _)| key == path) {
        let entry = cache.remove(index).expect("cache index exists");
        if entry.1.bytes == bytes {
            let snapshot = Arc::clone(&entry.1);
            cache.push_back(entry);
            return Ok(snapshot);
        }
    }
    // 作者: long。不存在的队列才是首次启动；已有空文件属于损坏，不能默默覆盖成新队列。
    let mut file: TaskStoreFile = serde_json::from_slice(&bytes)?;
    let mut indices = HashMap::with_capacity(file.tasks.len());
    for (index, task) in file.tasks.iter().enumerate() {
        if indices.insert(task.id.clone(), index).is_some() {
            return Err(TaskStoreError::DuplicateId(task.id.clone()));
        }
    }
    // 作者: long
    // 旧版队列没有 schema_version，serde 已按当前兼容版本补齐；显式未来版本则必须阻断读写，
    // 避免新字段被旧程序静默丢弃后覆盖用户任务。
    if file.schema_version > TASK_STORE_SCHEMA_VERSION {
        return Err(TaskStoreError::UnsupportedSchemaVersion(
            file.schema_version,
        ));
    }
    if file.schema_version == 0 {
        file.schema_version = TASK_STORE_SCHEMA_VERSION;
    }
    let snapshot = Arc::new(StoreSnapshot {
        cursor: digest.unwrap_or_else(|| store_bytes_cursor(&bytes)),
        bytes,
        file,
        indices,
    });
    if snapshot.bytes.len() <= MAX_CACHED_JSON_BYTES {
        let mut retained_bytes = cache
            .iter()
            .map(|(_, entry)| entry.bytes.len())
            .sum::<usize>();
        while cache.len() >= MAX_CACHED_STORES
            || retained_bytes + snapshot.bytes.len() > MAX_CACHED_JSON_BYTES
        {
            let (_, evicted) = cache.pop_front().expect("cache exceeds capacity");
            retained_bytes -= evicted.bytes.len();
        }
        cache.push_back((path.to_path_buf(), Arc::clone(&snapshot)));
    }
    Ok(snapshot)
}

fn default_store_path_from_env(
    xdg_data_home: Option<PathBuf>,
    home: Option<PathBuf>,
    appdata: Option<PathBuf>,
) -> PathBuf {
    if let Some(base) = non_empty_path(xdg_data_home) {
        return base.join("fluxdown").join("queue.json");
    }

    platform_default_store_path(non_empty_path(home), non_empty_path(appdata))
}

#[cfg(target_os = "macos")]
fn platform_default_store_path(home: Option<PathBuf>, _appdata: Option<PathBuf>) -> PathBuf {
    home.map(|home| {
        home.join("Library")
            .join("Application Support")
            .join("FluxDown")
            .join("queue.json")
    })
    .unwrap_or_else(|| PathBuf::from(".").join("fluxdown").join("queue.json"))
}

#[cfg(target_os = "windows")]
fn platform_default_store_path(home: Option<PathBuf>, appdata: Option<PathBuf>) -> PathBuf {
    appdata
        .or_else(|| home.map(|home| home.join("AppData").join("Roaming")))
        .map(|base| base.join("FluxDown").join("queue.json"))
        .unwrap_or_else(|| PathBuf::from(".").join("fluxdown").join("queue.json"))
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn platform_default_store_path(home: Option<PathBuf>, _appdata: Option<PathBuf>) -> PathBuf {
    let base = home
        .map(|home| home.join(".local/share"))
        .unwrap_or_else(|| PathBuf::from("."));
    base.join("fluxdown").join("queue.json")
}

fn legacy_default_store_path_for(path: &Path) -> Option<PathBuf> {
    if env_path("XDG_DATA_HOME").is_some() {
        return None;
    }
    let legacy_path = legacy_unix_default_store_path()?;
    if path == legacy_path {
        return None;
    }
    if path == default_store_path() {
        Some(legacy_path)
    } else {
        None
    }
}

fn legacy_unix_default_store_path() -> Option<PathBuf> {
    env_home_path().map(|home| {
        home.join(".local/share")
            .join("fluxdown")
            .join("queue.json")
    })
}

fn env_home_path() -> Option<PathBuf> {
    env_path("HOME")
        .or_else(|| env_path("USERPROFILE"))
        .or_else(env_windows_home_path)
}

fn env_windows_home_path() -> Option<PathBuf> {
    let drive = std::env::var_os("HOMEDRIVE")?;
    let path = std::env::var_os("HOMEPATH")?;
    Some(PathBuf::from(format!(
        "{}{}",
        drive.to_string_lossy(),
        path.to_string_lossy()
    )))
}

fn env_path(key: &str) -> Option<PathBuf> {
    std::env::var_os(key)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
}

fn non_empty_path(path: Option<PathBuf>) -> Option<PathBuf> {
    path.filter(|path| !path.as_os_str().is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(any(target_os = "macos", target_os = "windows"))]
    use std::ffi::OsString;

    #[tokio::test]
    async fn lightweight_reads_observe_external_pause_removal_and_corruption() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("queue.json");
        let store = TaskStore::new(&path);
        let task = store
            .enqueue(DownloadRequest::new(
                "https://example.test/file",
                temp.path(),
            ))
            .await
            .unwrap();
        assert_eq!(store.state(&task.id).await.unwrap(), DownloadState::Queued);
        let candidates = store.scheduling_snapshot().await.unwrap();
        assert!(store.queued_task(&candidates[0].0).await.unwrap().is_some());
        let before = std::fs::metadata(&path).unwrap();
        let original = std::fs::read_to_string(&path).unwrap();
        let edited = original.replace("\"queued\"", "\"paused\"");
        assert_eq!(edited.len(), original.len());
        std::fs::write(&path, edited).unwrap();
        std::fs::File::options()
            .write(true)
            .open(&path)
            .unwrap()
            .set_times(std::fs::FileTimes::new().set_modified(before.modified().unwrap()))
            .unwrap();
        assert_eq!(store.state(&task.id).await.unwrap(), DownloadState::Paused);
        assert!(store.queued_task(&candidates[0].0).await.unwrap().is_none());
        assert_eq!(
            store.scheduling_snapshot().await.unwrap(),
            vec![(task.id.clone(), DownloadState::Paused)]
        );
        store.remove(&task.id).await.unwrap();
        assert!(store.scheduling_snapshot().await.unwrap().is_empty());
        assert!(store.queued_task(&candidates[0].0).await.unwrap().is_none());
        assert!(matches!(
            store.state(&task.id).await,
            Err(TaskStoreError::NotFound(_))
        ));
        std::fs::write(&path, b"broken").unwrap();
        assert!(store.state(&task.id).await.is_err());
        assert!(store.scheduling_snapshot().await.is_err());
    }

    #[tokio::test]
    async fn cached_reads_observe_same_size_same_mtime_edits_and_atomic_replacement() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("queue.json");
        let store = TaskStore::new(&path);
        let task = store
            .enqueue(DownloadRequest::new(
                "https://example.test/old",
                temp.path(),
            ))
            .await
            .unwrap();
        store.get(&task.id).await.unwrap();
        let before = std::fs::metadata(&path).unwrap();
        let old = std::fs::read_to_string(&path).unwrap();
        let edited = old.replace("example.test/old", "example.test/new");
        assert_eq!(old.len(), edited.len());
        std::fs::write(&path, &edited).unwrap();
        std::fs::File::options()
            .write(true)
            .open(&path)
            .unwrap()
            .set_times(std::fs::FileTimes::new().set_modified(before.modified().unwrap()))
            .unwrap();
        assert!(
            TaskStore::new(&path)
                .get(&task.id)
                .await
                .unwrap()
                .source
                .ends_with("/new")
        );
        persist_atomically(&path, old.as_bytes()).unwrap();
        assert!(store.get(&task.id).await.unwrap().source.ends_with("/old"));
    }

    #[tokio::test]
    async fn hot_cache_never_masks_corruption_deletion_or_future_schema() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("queue.json");
        let store = TaskStore::new(&path);
        let task = store
            .enqueue(DownloadRequest::new(
                "https://example.test/file",
                temp.path(),
            ))
            .await
            .unwrap();
        let valid = std::fs::read(&path).unwrap();
        for invalid in ["", "{", r#"{"schema_version":99,"tasks":[]}"#] {
            store.get(&task.id).await.unwrap();
            std::fs::write(&path, invalid).unwrap();
            assert!(store.get(&task.id).await.is_err());
            assert!(
                store
                    .set_state(&task.id, DownloadState::Paused)
                    .await
                    .is_err()
            );
            assert_eq!(std::fs::read_to_string(&path).unwrap(), invalid);
            std::fs::write(&path, &valid).unwrap();
        }
        store.list().await.unwrap();
        std::fs::remove_file(&path).unwrap();
        assert!(store.list().await.unwrap().is_empty());
        std::fs::write(&path, valid).unwrap();
        assert_eq!(store.get(&task.id).await.unwrap().id, task.id);
        let duplicate = serde_json::json!({"tasks":[task.clone(), task]});
        std::fs::write(&path, serde_json::to_vec(&duplicate).unwrap()).unwrap();
        assert!(matches!(
            store.list().await,
            Err(TaskStoreError::DuplicateId(_))
        ));
    }

    #[tokio::test]
    async fn cached_mutations_preserve_updates_from_another_instance() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("queue.json");
        let first = TaskStore::new(&path);
        let second = TaskStore::new(&path);
        let a = first
            .enqueue(DownloadRequest::new("https://example.test/a", temp.path()))
            .await
            .unwrap();
        first.list().await.unwrap();
        let b = second
            .enqueue(DownloadRequest::new("https://example.test/b", temp.path()))
            .await
            .unwrap();
        first.set_state(&a.id, DownloadState::Paused).await.unwrap();
        assert_eq!(
            second.get(&a.id).await.unwrap().state,
            DownloadState::Paused
        );
        assert_eq!(first.get(&b.id).await.unwrap().state, DownloadState::Queued);
        second.remove(&a.id).await.unwrap();
        assert!(matches!(
            first.get(&a.id).await,
            Err(TaskStoreError::NotFound(_))
        ));
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    static STORE_ENV_LOCK: LazyLock<tokio::sync::Mutex<()>> =
        LazyLock::new(|| tokio::sync::Mutex::new(()));

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    struct EnvVarGuard {
        key: &'static str,
        old_value: Option<OsString>,
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    impl EnvVarGuard {
        fn set(key: &'static str, value: impl AsRef<std::ffi::OsStr>) -> Self {
            let old_value = std::env::var_os(key);
            // 作者: long
            // 默认队列路径依赖进程环境变量；测试用临时 HOME/XDG 隔离真实用户队列，避免迁移逻辑读写本机数据。
            unsafe {
                std::env::set_var(key, value);
            }
            Self { key, old_value }
        }

        fn remove(key: &'static str) -> Self {
            let old_value = std::env::var_os(key);
            // 作者: long
            // XDG 显式覆盖会关闭旧路径迁移；测试迁移时必须临时移除它，才能验证 macOS 原生路径兼容旧队列。
            unsafe {
                std::env::remove_var(key);
            }
            Self { key, old_value }
        }
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    impl Drop for EnvVarGuard {
        fn drop(&mut self) {
            // 作者: long
            // 环境变量是进程级状态，恢复原值能避免并行测试之间互相污染默认路径。
            unsafe {
                if let Some(old_value) = &self.old_value {
                    std::env::set_var(self.key, old_value);
                } else {
                    std::env::remove_var(self.key);
                }
            }
        }
    }

    #[tokio::test]
    async fn batch_rejects_duplicate_ids_and_stale_terminal_snapshots() {
        let temp = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp.path().join("queue.json"));
        let request = DownloadRequest::new("https://example.test/file", temp.path());
        let original = store.enqueue(request.clone()).await.unwrap();
        let mut duplicate = request;
        duplicate.task_id = Some(original.id.clone());
        assert!(matches!(
            store.enqueue(duplicate).await,
            Err(TaskStoreError::DuplicateId(_))
        ));
        let running = store
            .set_state(&original.id, DownloadState::Running)
            .await
            .unwrap();
        for bytes in 1..20 {
            store
                .set_progress_if_running(&original.id, bytes, Some(20), 0)
                .await
                .unwrap();
        }
        let progressed = store.get(&original.id).await.unwrap();
        let mut done = running;
        done.set_state(DownloadState::Finished);
        let done = store.finish_attempt(done, None).await.unwrap();
        assert!(done.revision > progressed.revision);
        assert!(done.updated_at_ms > progressed.updated_at_ms);
        let mut stale = original.clone();
        stale.updated_at_ms = done.updated_at_ms;
        assert_eq!(
            store.upsert(stale.clone()).await.unwrap().state,
            DownloadState::Finished
        );
        stale.updated_at_ms += 1000;
        assert_eq!(
            store.upsert(stale).await.unwrap().state,
            DownloadState::Finished
        );
        let before = fs::read(store.path()).await.unwrap();
        assert!(
            store
                .upsert_many(vec![original.clone(), original])
                .await
                .is_err()
        );
        assert_eq!(fs::read(store.path()).await.unwrap(), before);
    }

    #[tokio::test]
    async fn persists_tasks() {
        let path =
            std::env::temp_dir().join(format!("fluxdown-store-{}.json", uuid::Uuid::new_v4()));
        let store = TaskStore::new(&path);
        let task = store
            .enqueue(DownloadRequest::new("https://example.com/file.bin", "/tmp"))
            .await
            .unwrap();

        let raw = fs::read_to_string(&path).await.unwrap();
        let value: serde_json::Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(value["schema_version"], TASK_STORE_SCHEMA_VERSION);

        assert_eq!(store.list().await.unwrap().len(), 1);
        let updated = store
            .set_state(&task.id, DownloadState::Paused)
            .await
            .unwrap();
        assert_eq!(updated.state, DownloadState::Paused);
        assert_eq!(
            store.get(&task.id).await.unwrap().state,
            DownloadState::Paused
        );
        store.remove(&task.id).await.unwrap();
        assert!(store.list().await.unwrap().is_empty());
        let _ = fs::remove_file(path).await;
    }

    #[tokio::test]
    async fn simultaneous_claims_share_capacity_and_preserve_user_pause() {
        let temp = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp.path().join("queue.json"));
        let first = store
            .enqueue(DownloadRequest::new("https://example.test/a", temp.path()))
            .await
            .unwrap();
        let second = store
            .enqueue(DownloadRequest::new("https://example.test/b", temp.path()))
            .await
            .unwrap();
        let other = TaskStore::new(store.path());
        let (a, b) = tokio::join!(
            store.claim_task(&first, false, Some(1)),
            other.claim_task(&second, false, Some(1))
        );
        assert_eq!(
            usize::from(a.unwrap().is_some()) + usize::from(b.unwrap().is_some()),
            1
        );
        let running = store
            .list()
            .await
            .unwrap()
            .into_iter()
            .find(|task| task.state == DownloadState::Running)
            .unwrap();
        store
            .set_state(&running.id, DownloadState::Paused)
            .await
            .unwrap();
        assert!(
            store
                .claim_task(&running, false, Some(1))
                .await
                .unwrap()
                .is_none()
        );
        let mut finished = running;
        finished.set_state(DownloadState::Finished);
        assert_eq!(
            store
                .finish_attempt(finished.clone(), None)
                .await
                .unwrap()
                .state,
            DownloadState::Paused
        );
        store
            .set_state(&finished.id, DownloadState::Queued)
            .await
            .unwrap();
        assert_eq!(
            store.finish_attempt(finished, None).await.unwrap().state,
            DownloadState::Queued
        );
    }

    #[tokio::test]
    async fn paused_completion_updates_bytes_only_for_the_same_pause() {
        let temp = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new("https://example.test/a", temp.path()))
            .await
            .unwrap();
        let paused = store
            .set_state(&task.id, DownloadState::Paused)
            .await
            .unwrap();
        let mut settled = paused.clone();
        settled.set_progress(64, Some(128));
        let saved = store
            .finish_attempt(settled.clone(), Some(paused.updated_at_ms))
            .await
            .unwrap();
        assert_eq!(saved.state, DownloadState::Paused);
        assert_eq!(saved.downloaded_bytes, 64);
        assert_eq!(saved.current_speed_bytes_per_second, 0);

        let mut newer = saved.clone();
        newer.updated_at_ms += 10;
        store.upsert(newer.clone()).await.unwrap();
        settled.set_progress(100, Some(128));
        let unchanged = store
            .finish_attempt(settled.clone(), Some(saved.updated_at_ms))
            .await
            .unwrap();
        assert_eq!(unchanged.downloaded_bytes, 64);
        assert_eq!(unchanged.updated_at_ms, newer.updated_at_ms);

        store.request_restart(&task.id).await.unwrap();
        let restarted = store
            .finish_attempt(settled, Some(newer.updated_at_ms))
            .await
            .unwrap();
        assert_eq!(restarted.state, DownloadState::Queued);
        assert!(restarted.restart_pending);
        assert_eq!(restarted.downloaded_bytes, 0);
    }

    #[tokio::test]
    async fn active_execution_lock_prevents_stale_recovery_until_released() {
        let temp = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp.path().join("queue.json"));
        let mut task = store
            .enqueue(DownloadRequest::new("https://example.test/a", temp.path()))
            .await
            .unwrap();
        task.set_state(DownloadState::Running);
        task.updated_at_ms = 0;
        store.update(task.clone()).await.unwrap();
        let guard = store.try_lock_task(&task.id).await.unwrap().unwrap();
        assert!(
            TaskStore::new(store.path())
                .try_lock_task(&task.id)
                .await
                .unwrap()
                .is_none()
        );
        assert!(
            store
                .recover_stale_running(Duration::from_secs(1))
                .await
                .unwrap()
                .is_empty()
        );
        drop(guard);
        assert_eq!(
            store
                .recover_stale_running(Duration::from_secs(1))
                .await
                .unwrap()
                .len(),
            1
        );
        assert_eq!(
            store.get(&task.id).await.unwrap().state,
            DownloadState::Paused
        );
    }

    #[tokio::test]
    async fn reads_unversioned_legacy_queue_as_current_schema() {
        let temp_dir = tempfile::tempdir().unwrap();
        let path = temp_dir.path().join("queue.json");
        fs::write(&path, r#"{"tasks":[]}"#).await.unwrap();

        let store = TaskStore::new(&path);
        assert!(store.list().await.unwrap().is_empty());
        store
            .enqueue(DownloadRequest::new(
                "https://example.com/legacy.bin",
                "/tmp",
            ))
            .await
            .unwrap();

        let value: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&path).await.unwrap()).unwrap();
        assert_eq!(value["schema_version"], TASK_STORE_SCHEMA_VERSION);
    }

    #[tokio::test]
    async fn removes_task_with_tombstone_and_rejects_stale_upsert() {
        let temp_dir = tempfile::tempdir().unwrap();
        let path = temp_dir.path().join("queue.json");
        let store = TaskStore::new(&path);
        let task = store
            .enqueue(DownloadRequest::new("https://example.com/file.bin", "/tmp"))
            .await
            .unwrap();
        let mut stale = task.clone();
        stale.updated_at_ms = stale.updated_at_ms.saturating_sub(1);

        store.remove(&task.id).await.unwrap();
        assert!(store.list().await.unwrap().is_empty());
        let raw: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&path).await.unwrap()).unwrap();
        assert!(raw["deleted_task_ids"][&task.id].as_u64().is_some());

        store.upsert(stale).await.unwrap();
        assert!(store.list().await.unwrap().is_empty());
    }

    #[tokio::test]
    async fn ignores_stale_upsert_for_an_existing_newer_task() {
        let temp_dir = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new("https://example.com/file.bin", "/tmp"))
            .await
            .unwrap();

        let mut running = task.clone();
        running.set_state(DownloadState::Running);
        store.update(running.clone()).await.unwrap();

        let mut stale = task;
        stale.updated_at_ms = running.updated_at_ms.saturating_sub(1);
        let returned = store.upsert(stale).await.unwrap();
        let persisted = store.get(&running.id).await.unwrap();

        assert_eq!(returned.state, DownloadState::Running);
        assert_eq!(persisted.state, DownloadState::Running);
        assert_eq!(persisted.updated_at_ms, running.updated_at_ms);
    }

    #[tokio::test]
    async fn newer_upsert_clears_tombstone_for_an_explicit_recreated_task() {
        let temp_dir = tempfile::tempdir().unwrap();
        let path = temp_dir.path().join("queue.json");
        let store = TaskStore::new(&path);
        let task = store
            .enqueue(DownloadRequest::new("https://example.com/file.bin", "/tmp"))
            .await
            .unwrap();
        store.remove(&task.id).await.unwrap();
        let mut recreated = task.clone();
        recreated.updated_at_ms = now_ms().saturating_add(1);

        store.upsert(recreated.clone()).await.unwrap();
        assert_eq!(store.list().await.unwrap()[0].id, recreated.id);
        let raw: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&path).await.unwrap()).unwrap();
        assert!(raw["deleted_task_ids"].get(&task.id).is_none());
    }

    #[tokio::test]
    async fn rejects_a_future_queue_schema_without_overwriting_it() {
        let temp_dir = tempfile::tempdir().unwrap();
        let path = temp_dir.path().join("queue.json");
        let raw = r#"{"schema_version":99,"tasks":[]}"#;
        fs::write(&path, raw).await.unwrap();

        let store = TaskStore::new(&path);
        let error = store.list().await.unwrap_err();
        assert!(matches!(
            error,
            TaskStoreError::UnsupportedSchemaVersion(99)
        ));
        assert_eq!(fs::read_to_string(&path).await.unwrap(), raw);
    }

    #[tokio::test]
    async fn atomically_replaces_existing_store_file() {
        let temp_dir = tempfile::tempdir().unwrap();
        let path = temp_dir.path().join("queue.json");
        fs::write(&path, r#"{"tasks":[]}"#).await.unwrap();

        let store = TaskStore::new(&path);
        store
            .enqueue(DownloadRequest::new("https://example.com/file.bin", "/tmp"))
            .await
            .unwrap();

        let source = fs::read_to_string(&path).await.unwrap();
        assert!(source.contains("https://example.com/file.bin"));
        assert!(serde_json::from_str::<serde_json::Value>(&source).is_ok());

        let mut entries = fs::read_dir(temp_dir.path()).await.unwrap();
        let mut entry_count = 0;
        while entries.next_entry().await.unwrap().is_some() {
            entry_count += 1;
        }
        assert_eq!(entry_count, 2);
        assert!(temp_dir.path().join("queue.json.lock").exists());
    }

    #[tokio::test]
    async fn recovers_stale_running_tasks_as_paused() {
        let temp_dir = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new("https://example.com/file.bin", "/tmp"))
            .await
            .unwrap();
        let mut running = task;
        running.set_state(DownloadState::Running);
        running.updated_at_ms = running.updated_at_ms.saturating_sub(10_000);
        store.update(running.clone()).await.unwrap();

        let recovered = store
            .recover_stale_running(Duration::from_secs(1))
            .await
            .unwrap();
        let persisted = store.get(&running.id).await.unwrap();

        assert_eq!(recovered.len(), 1);
        assert_eq!(persisted.state, DownloadState::Paused);
        assert_eq!(persisted.current_speed_bytes_per_second, 0);
        assert!(persisted.error.unwrap().contains("任务中断"));
    }

    #[tokio::test]
    async fn recovers_recent_running_tasks_when_process_restart_is_known() {
        let temp_dir = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new("https://example.com/file.bin", "/tmp"))
            .await
            .unwrap();
        let mut running = task;
        running.set_state(DownloadState::Running);
        running.set_progress_with_speed(64, Some(128), 32);
        store.update(running.clone()).await.unwrap();

        let recovered = store.recover_interrupted_running().await.unwrap();
        let persisted = store.get(&running.id).await.unwrap();

        assert_eq!(recovered.len(), 1);
        assert_eq!(persisted.state, DownloadState::Paused);
        assert_eq!(persisted.downloaded_bytes, 64);
        assert_eq!(persisted.total_bytes, Some(128));
        assert_eq!(persisted.current_speed_bytes_per_second, 0);
        assert!(persisted.error.unwrap().contains("任务中断"));
    }

    #[tokio::test]
    async fn keeps_recent_running_tasks_active() {
        let temp_dir = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp_dir.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new("https://example.com/file.bin", "/tmp"))
            .await
            .unwrap();
        let mut running = task;
        running.set_state(DownloadState::Running);
        store.update(running.clone()).await.unwrap();

        let recovered = store
            .recover_stale_running(Duration::from_secs(60))
            .await
            .unwrap();
        let persisted = store.get(&running.id).await.unwrap();

        assert!(recovered.is_empty());
        assert_eq!(persisted.state, DownloadState::Running);
    }

    #[test]
    fn xdg_data_home_keeps_explicit_queue_override() {
        let xdg = PathBuf::from("/tmp/fluxdown-xdg-test");
        let home = PathBuf::from("/tmp/fluxdown-home-test");

        assert_eq!(
            default_store_path_from_env(Some(xdg.clone()), Some(home), None),
            xdg.join("fluxdown").join("queue.json")
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn empty_xdg_data_home_falls_back_to_macos_native_path() {
        let home = PathBuf::from("/Users/example");

        assert_eq!(
            default_store_path_from_env(Some(PathBuf::new()), Some(home.clone()), None),
            home.join("Library")
                .join("Application Support")
                .join("FluxDown")
                .join("queue.json")
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_default_store_path_uses_application_support() {
        let home = PathBuf::from("/Users/example");

        assert_eq!(
            default_store_path_from_env(None, Some(home.clone()), None),
            home.join("Library")
                .join("Application Support")
                .join("FluxDown")
                .join("queue.json")
        );
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn macos_default_store_reads_legacy_unix_queue_when_native_queue_is_missing() {
        let _guard = STORE_ENV_LOCK.lock().await;
        let temp_dir = tempfile::tempdir().unwrap();
        let home = temp_dir.path().join("home");
        let _home_guard = EnvVarGuard::set("HOME", &home);
        let _xdg_guard = EnvVarGuard::remove("XDG_DATA_HOME");
        let _appdata_guard = EnvVarGuard::remove("APPDATA");

        let legacy_path = home
            .join(".local/share")
            .join("fluxdown")
            .join("queue.json");
        let native_path = home
            .join("Library")
            .join("Application Support")
            .join("FluxDown")
            .join("queue.json");
        let legacy_store = TaskStore::new(&legacy_path);
        let legacy_task = legacy_store
            .enqueue(DownloadRequest::new(
                "https://example.com/legacy.bin",
                "/tmp",
            ))
            .await
            .unwrap();

        let default_store = TaskStore::new(default_store_path());

        let tasks = default_store.list().await.unwrap();
        assert_eq!(default_store.path(), native_path.as_path());
        assert_eq!(tasks.len(), 1);
        assert_eq!(tasks[0].id, legacy_task.id);
        assert!(!native_path.exists());

        default_store
            .enqueue(DownloadRequest::new(
                "https://example.com/native.bin",
                "/tmp",
            ))
            .await
            .unwrap();

        assert!(native_path.exists());
        assert_eq!(default_store.list().await.unwrap().len(), 2);
    }

    #[cfg(target_os = "windows")]
    #[tokio::test]
    async fn windows_default_store_reads_legacy_unix_queue_from_userprofile() {
        let _guard = STORE_ENV_LOCK.lock().await;
        let temp_dir = tempfile::tempdir().unwrap();
        let home = temp_dir.path().join("home");
        let appdata = home.join("AppData").join("Roaming");
        let _home_guard = EnvVarGuard::remove("HOME");
        let _userprofile_guard = EnvVarGuard::set("USERPROFILE", &home);
        let _xdg_guard = EnvVarGuard::remove("XDG_DATA_HOME");
        let _appdata_guard = EnvVarGuard::remove("APPDATA");

        let legacy_path = home
            .join(".local/share")
            .join("fluxdown")
            .join("queue.json");
        let native_path = appdata.join("FluxDown").join("queue.json");
        let legacy_store = TaskStore::new(&legacy_path);
        let legacy_task = legacy_store
            .enqueue(DownloadRequest::new(
                "https://example.com/windows-legacy.bin",
                "downloads",
            ))
            .await
            .unwrap();

        let default_store = TaskStore::new(default_store_path());

        let tasks = default_store.list().await.unwrap();
        assert_eq!(default_store.path(), native_path.as_path());
        assert_eq!(tasks.len(), 1);
        assert_eq!(tasks[0].id, legacy_task.id);
        assert!(!native_path.exists());

        // 作者: long
        // Windows 升级后首次写入要把旧队列一起带到原生目录，否则用户会以为历史任务被清空。
        default_store
            .enqueue(DownloadRequest::new(
                "https://example.com/windows-native.bin",
                "downloads",
            ))
            .await
            .unwrap();

        assert!(native_path.exists());
        assert_eq!(default_store.list().await.unwrap().len(), 2);
    }
}
