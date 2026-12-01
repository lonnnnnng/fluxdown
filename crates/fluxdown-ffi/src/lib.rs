//! FluxDown FFI：把 Rust 下载核心暴露给移动端（Flutter `dart:ffi`）使用。
//!
//! 约定：
//! - 所有导出函数接收/返回 UTF-8 JSON 字符串（`char*`），调用方通过
//!   `fluxdown_string_free` 释放返回值，输入字符串由调用方持有并释放。
//! - 每个返回值都是统一信封：`{"ok":true,"data":...}` 或 `{"ok":false,"error":"..."}`，
//!   解析失败/panic 都收敛为 ok=false，保证跨语言边界不抛异常。
//! - 异步能力通过常驻 tokio 多线程运行时驱动，FFI 调用本身保持同步签名。

use std::{
    collections::{HashMap, HashSet},
    ffi::{CStr, CString},
    os::raw::{c_char, c_int},
    sync::{
        Arc, Mutex as StdMutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
    time::{SystemTime, UNIX_EPOCH},
};

use fluxdown_core::{
    DEFAULT_DOWNLOAD_THREAD_COUNT, DEFAULT_QUEUE_CONCURRENCY, DEFAULT_RETRY_ATTEMPTS,
    DownloadOptions, DownloadRequest, DownloadState, QueueRunner, QueueRunnerOptions,
    StoredCredential, TaskStore, TorrentFileMetadata, default_store_path, detect_protocol,
    runtime_support_status, torrent_details,
};
use serde_json::json;
use tokio::{runtime::Runtime, sync::Mutex};

mod preview;
mod queue_api;

static RUNTIME: OnceLock<Runtime> = OnceLock::new();
static QUEUE_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
static ASYNC_RUNS: OnceLock<StdMutex<HashMap<String, Arc<StdMutex<AsyncRunState>>>>> =
    OnceLock::new();
static ACTIVE_QUEUED_STORES: OnceLock<StdMutex<HashSet<String>>> = OnceLock::new();
static NEXT_ASYNC_RUN_ID: AtomicU64 = AtomicU64::new(1);

enum AsyncRunState {
    Running,
    Finished(serde_json::Value),
    Failed(String),
}

fn runtime() -> &'static Runtime {
    RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .expect("fluxdown ffi tokio runtime")
    })
}

fn queue_lock() -> &'static Mutex<()> {
    QUEUE_LOCK.get_or_init(|| Mutex::new(()))
}

fn async_runs() -> &'static StdMutex<HashMap<String, Arc<StdMutex<AsyncRunState>>>> {
    ASYNC_RUNS.get_or_init(|| StdMutex::new(HashMap::new()))
}

fn active_queued_stores() -> &'static StdMutex<HashSet<String>> {
    ACTIVE_QUEUED_STORES.get_or_init(|| StdMutex::new(HashSet::new()))
}

fn expire_completed_run(state: &Arc<StdMutex<AsyncRunState>>) {
    let state = Arc::downgrade(state);
    runtime().spawn(async move {
        // 作者: long。观察者异常退出也不能永久保留完整报告；终态留五分钟供正常轮询取回。
        tokio::time::sleep(std::time::Duration::from_secs(300)).await;
        if let Some(state) = state.upgrade() {
            async_runs()
                .lock()
                .expect("async run registry poisoned")
                .retain(|_, candidate| !Arc::ptr_eq(candidate, &state));
        }
    });
}

fn next_async_run_id() -> String {
    let millis = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis())
        .unwrap_or_default();
    let sequence = NEXT_ASYNC_RUN_ID.fetch_add(1, Ordering::Relaxed);
    format!("run-{millis}-{sequence}")
}

fn cstr_to_string(pointer: *const c_char) -> String {
    if pointer.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(pointer) }
        .to_string_lossy()
        .into_owned()
}

fn string_to_cstr(value: String) -> *mut c_char {
    // 作者: long
    // CString 不能包含内部 NUL；JSON 序列化不会产生 NUL，这里兜底替换避免 UB。
    let sanitized = value.replace('\0', " ");
    match CString::new(sanitized) {
        Ok(value) => value.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}

fn envelope<T: serde::Serialize>(result: Result<T, String>) -> String {
    match result {
        Ok(data) => json!({ "ok": true, "data": data }).to_string(),
        Err(error) => json!({ "ok": false, "error": error }).to_string(),
    }
}

/// 释放 FFI 返回的字符串。传入非本模块分配的指针是未定义行为。
// 作者: long
// C ABI 必须保持可由 Dart FFI 直接调用的安全函数签名；调用方通过上面的契约负责传入本模块返回的指针。
#[allow(clippy::not_unsafe_ptr_arg_deref)]
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_string_free(pointer: *mut c_char) {
    if pointer.is_null() {
        return;
    }
    unsafe {
        drop(CString::from_raw(pointer));
    }
}

/// 协议识别：`{"ok":true,"data":{"protocol":"https","support":{...}}}`。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_detect(source: *const c_char) -> *mut c_char {
    let source = cstr_to_string(source);
    let protocol = detect_protocol(&source);
    let output = runtime().block_on(async {
        let support = runtime_support_status(protocol).await;
        json!({ "protocol": protocol.as_str(), "support": support })
    });
    string_to_cstr(envelope::<serde_json::Value>(Ok(output)))
}

/// 协议运行时支持状态。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_support(source: *const c_char) -> *mut c_char {
    let source = cstr_to_string(source);
    let output = runtime().block_on(async {
        serde_json::to_value(runtime_support_status(detect_protocol(&source)).await)
            .unwrap_or(serde_json::Value::Null)
    });
    string_to_cstr(envelope::<serde_json::Value>(Ok(output)))
}

/// 异步读取 Torrent/Magnet 元数据，不创建业务队列任务。
///
/// `task_id` 为空时读取本地/远程种子或通过 Magnet 获取临时 metadata；
/// 非空时优先读取 Rust 队列中正在运行任务的实时详情。返回值只包含异步句柄，
/// 结果通过现有 `fluxdown_queue_run_status` 的 `report` 字段读取。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_torrent_details_async(
    source: *const c_char,
    task_id: *const c_char,
) -> *mut c_char {
    let source = cstr_to_string(source);
    let task_id = cstr_to_string(task_id);
    if source.trim().is_empty() {
        return string_to_cstr(envelope::<serde_json::Value>(Err(
            "Torrent/Magnet 地址不能为空".to_string(),
        )));
    }

    preview::start(async move {
        // 作者: long
        // 元数据解析可能等待 Magnet 的 tracker/DHT，不能阻塞 Dart UI 线程，统一复用异步句柄轮询模型。
        let task_id = (!task_id.trim().is_empty()).then_some(task_id);
        torrent_details(&source, task_id.as_deref())
            .await
            .map_err(|error| error.to_string())
            .and_then(|details| serde_json::to_value(details).map_err(|error| error.to_string()))
    })
}

/// 队列列表：`data` 为统一任务 schema 数组（与桌面端 serde JSON 对齐）。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_list(store_path: *const c_char) -> *mut c_char {
    let store_path = cstr_to_string(store_path);
    let output = runtime().block_on(async {
        let _guard = queue_lock().lock().await;
        let store = open_store(&store_path);
        store
            .recover_stale_running(std::time::Duration::from_secs(5 * 60))
            .await
            .map_err(|error| error.to_string())?;
        let tasks = store.list().await.map_err(|error| error.to_string())?;
        serde_json::to_value(tasks).map_err(|error| error.to_string())
    });
    string_to_cstr(envelope::<serde_json::Value>(output))
}

/// 入队任务：`request_json` 为统一任务请求对象
/// `{"source":..,"outputDir":..,"fileName":..,"credentialRef":..,"expectedSha256":..,"torrentFileIndices":[..],"torrentName":..,"torrentFiles":[..],"speedLimitMbps":..,"hlsVariantIndex":..,"hlsKeepTransportStream":..}`。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_add(
    store_path: *const c_char,
    request_json: *const c_char,
) -> *mut c_char {
    let store_path = cstr_to_string(store_path);
    let request_json = cstr_to_string(request_json);
    let output = runtime().block_on(async {
        let _guard = queue_lock().lock().await;
        let payload: serde_json::Value = serde_json::from_str(&request_json)
            .map_err(|error| format!("请求 JSON 无法解析: {error}"))?;
        let request = request_from_payload(&payload)?;
        let task = open_store(&store_path)
            .enqueue(request)
            .await
            .map_err(|error| error.to_string())?;
        serde_json::to_value(task).map_err(|error| error.to_string())
    });
    string_to_cstr(envelope::<serde_json::Value>(output))
}

/// 幂等导入 Flutter 任务：任务不存在时插入，已存在时按同一 ID 更新完整 schema。
/// 该入口只用于跨端队列迁移，普通新建任务仍使用 `fluxdown_queue_add`。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_upsert(
    store_path: *const c_char,
    task_json: *const c_char,
) -> *mut c_char {
    let store_path = cstr_to_string(store_path);
    let task_json = cstr_to_string(task_json);
    let output = runtime().block_on(async {
        let _guard = queue_lock().lock().await;
        let payload: serde_json::Value = serde_json::from_str(&task_json)
            .map_err(|error| format!("任务 JSON 无法解析: {error}"))?;
        let task = task_from_import_payload(&payload)?;
        let task = open_store(&store_path)
            .upsert(task)
            .await
            .map_err(|error| error.to_string())?;
        serde_json::to_value(task).map_err(|error| error.to_string())
    });
    string_to_cstr(envelope::<serde_json::Value>(output))
}

/// 作者: long。移动端批量同步只持有一次存储锁，避免大队列逐任务 JSON 回写。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_upsert_many(
    store_path: *const c_char,
    tasks_json: *const c_char,
) -> *mut c_char {
    let store_path = cstr_to_string(store_path);
    let tasks_json = cstr_to_string(tasks_json);
    let output = runtime().block_on(async {
        let _guard = queue_lock().lock().await;
        let payloads: Vec<serde_json::Value> =
            serde_json::from_str(&tasks_json).map_err(|e| e.to_string())?;
        let tasks = payloads
            .iter()
            .map(task_from_import_payload)
            .collect::<Result<Vec<_>, _>>()?;
        let saved = open_store(&store_path)
            .upsert_many(tasks)
            .await
            .map_err(|e| e.to_string())?;
        serde_json::to_value(saved).map_err(|e| e.to_string())
    });
    string_to_cstr(envelope::<serde_json::Value>(output))
}

/// 启动指定任务并等待结束（供移动端“点击任务开始/继续”使用）。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_run(
    store_path: *const c_char,
    task_id: *const c_char,
) -> *mut c_char {
    let store_path = cstr_to_string(store_path);
    let task_id = cstr_to_string(task_id);
    let output = runtime().block_on(async {
        let _guard = queue_lock().lock().await;
        let store = open_store(&store_path);
        let report = QueueRunner::new(store)
            .run_task_with_options(&task_id, QueueRunnerOptions::default())
            .await
            .map_err(|error| error.to_string())?;
        serde_json::to_value(report).map_err(|error| error.to_string())
    });
    string_to_cstr(envelope::<serde_json::Value>(output))
}

/// 启动非阻塞任务，返回 `{"runId":"..."}`；下载状态继续通过 queue_list 读取真实任务进度。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_run_async(
    store_path: *const c_char,
    task_id: *const c_char,
) -> *mut c_char {
    let store_path = cstr_to_string(store_path);
    let task_id = cstr_to_string(task_id);
    let run_id = spawn_async_task(store_path, task_id, QueueRunnerOptions::default());

    string_to_cstr(envelope::<serde_json::Value>(Ok(
        json!({ "runId": run_id }),
    )))
}

/// 启动带移动端设置的单任务异步下载；队列并发字段在单任务入口中不参与调度。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_run_with_options_async(
    store_path: *const c_char,
    task_id: *const c_char,
    options_json: *const c_char,
) -> *mut c_char {
    let store_path = cstr_to_string(store_path);
    let task_id = cstr_to_string(task_id);
    let (_, options) = match queue_options_from_json(&cstr_to_string(options_json)) {
        Ok(options) => options,
        Err(error) => return string_to_cstr(envelope::<serde_json::Value>(Err(error))),
    };
    let run_id = spawn_async_task(store_path, task_id, options);
    string_to_cstr(envelope::<serde_json::Value>(Ok(
        json!({ "runId": run_id }),
    )))
}

fn spawn_async_task(store_path: String, task_id: String, options: QueueRunnerOptions) -> String {
    let run_id = next_async_run_id();
    let state = Arc::new(StdMutex::new(AsyncRunState::Running));
    {
        let mut runs = async_runs().lock().expect("async run registry poisoned");
        runs.insert(run_id.clone(), Arc::clone(&state));
    }

    runtime().spawn(async move {
        // 作者: long
        // 异步任务不持有 FFI 全局锁，否则 pause/resume 无法在下载期间写入任务状态；TaskStore 自身的进程锁负责并发落盘。
        let result = {
            let store = open_store(&store_path);
            QueueRunner::new(store)
                .run_task_with_options(&task_id, options)
                .await
                .map_err(|error| error.to_string())
                .and_then(|report| serde_json::to_value(report).map_err(|error| error.to_string()))
        };
        let mut current = state.lock().expect("async run state poisoned");
        *current = match result {
            Ok(report) => AsyncRunState::Finished(report),
            Err(error) => AsyncRunState::Failed(error),
        };
        drop(current);
        expire_completed_run(&state);
    });
    run_id
}

/// 按移动端设置异步运行队列。`options_json` 支持 concurrency/threadCount/retryAttempts，
/// 以及 speedLimitKbps（KiB/s 字节限速，0/缺省表示不限速）。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_run_queued_async(
    store_path: *const c_char,
    options_json: *const c_char,
) -> *mut c_char {
    let store_path = cstr_to_string(store_path);
    let options_json = cstr_to_string(options_json);
    let (concurrency, options) = match queue_options_from_json(&options_json) {
        Ok(options) => options,
        Err(error) => return string_to_cstr(envelope::<serde_json::Value>(Err(error))),
    };
    {
        let mut active = active_queued_stores()
            .lock()
            .expect("active queue registry poisoned");
        if !active.insert(store_path.clone()) {
            return string_to_cstr(envelope::<serde_json::Value>(Err(
                "该队列已有异步运行任务".to_string()
            )));
        }
    }
    let run_id = next_async_run_id();
    let state = Arc::new(StdMutex::new(AsyncRunState::Running));
    {
        let mut runs = async_runs().lock().expect("async run registry poisoned");
        runs.insert(run_id.clone(), Arc::clone(&state));
    }

    runtime().spawn(async move {
        // 作者: long
        // 队列运行使用核心的并发调度器，设置参数只在任务启动时读取一次，避免运行中途改变槽位造成状态漂移。
        let result = QueueRunner::new(open_store(&store_path))
            .run_queued_with_options(concurrency, options)
            .await
            .map_err(|error| error.to_string())
            .and_then(|report| serde_json::to_value(report).map_err(|error| error.to_string()));
        let mut current = state.lock().expect("async run state poisoned");
        *current = match result {
            Ok(report) => AsyncRunState::Finished(report),
            Err(error) => AsyncRunState::Failed(error),
        };
        drop(current);
        expire_completed_run(&state);
        active_queued_stores()
            .lock()
            .expect("active queue registry poisoned")
            .remove(&store_path);
    });

    string_to_cstr(envelope::<serde_json::Value>(Ok(
        json!({ "runId": run_id }),
    )))
}

/// 查询非阻塞任务：running / finished / failed。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_run_status(run_id: *const c_char) -> *mut c_char {
    let run_id = cstr_to_string(run_id);
    let output = async_runs()
        .lock()
        .expect("async run registry poisoned")
        .get(&run_id)
        .cloned()
        .ok_or_else(|| format!("异步运行不存在: {run_id}"))
        .map(|state| {
            let state = state.lock().expect("async run state poisoned");
            match &*state {
                AsyncRunState::Running => json!({ "runId": run_id, "state": "running" }),
                AsyncRunState::Finished(report) => {
                    json!({ "runId": run_id, "state": "finished", "report": report })
                }
                AsyncRunState::Failed(error) => {
                    json!({ "runId": run_id, "state": "failed", "error": error })
                }
            }
        });
    string_to_cstr(envelope(output))
}

/// 删除已完成或失败的异步运行句柄，避免长时间运行的 App 累积状态。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_run_forget(run_id: *const c_char) -> *mut c_char {
    let run_id = cstr_to_string(run_id);
    let mut runs = async_runs().lock().expect("async run registry poisoned");
    let Some(state) = runs.get(&run_id).cloned() else {
        return string_to_cstr(envelope::<serde_json::Value>(Err(format!(
            "异步运行不存在: {run_id}"
        ))));
    };
    if matches!(
        &*state.lock().expect("async run state poisoned"),
        AsyncRunState::Running
    ) {
        return string_to_cstr(envelope::<serde_json::Value>(Err(
            "异步运行仍在执行，不能回收句柄".to_string(),
        )));
    }
    runs.remove(&run_id);
    string_to_cstr(envelope::<serde_json::Value>(Ok(
        json!({ "runId": run_id }),
    )))
}

/// 通过任务状态触发正在执行的 Rust 下载取消；运行器会在下一次轮询时停止并保留断点。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_pause(
    store_path: *const c_char,
    task_id: *const c_char,
) -> *mut c_char {
    let store_path = cstr_to_string(store_path);
    let task_id = cstr_to_string(task_id);
    let output = runtime().block_on(async {
        let task = open_store(&store_path)
            .transition(
                &task_id,
                &[DownloadState::Running, DownloadState::Queued],
                DownloadState::Paused,
            )
            .await
            .map_err(|error| error.to_string())?;
        serde_json::to_value(task).map_err(|error| error.to_string())
    });
    string_to_cstr(envelope::<serde_json::Value>(output))
}

/// 将暂停任务重新置为 queued，供异步句柄或移动控制器继续执行。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_resume(
    store_path: *const c_char,
    task_id: *const c_char,
) -> *mut c_char {
    let store_path = cstr_to_string(store_path);
    let task_id = cstr_to_string(task_id);
    let output = runtime().block_on(async {
        let task = open_store(&store_path)
            .transition(
                &task_id,
                &[DownloadState::Paused, DownloadState::Failed],
                DownloadState::Queued,
            )
            .await
            .map_err(|error| error.to_string())?;
        serde_json::to_value(task).map_err(|error| error.to_string())
    });
    string_to_cstr(envelope::<serde_json::Value>(output))
}

/// 从 Rust 队列移除任务；移动端删除任务前先调用该接口，避免 native queue.json 留下孤儿任务。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_remove(
    store_path: *const c_char,
    task_id: *const c_char,
) -> *mut c_char {
    let store_path = cstr_to_string(store_path);
    let task_id = cstr_to_string(task_id);
    let output = runtime().block_on(async {
        open_store(&store_path)
            .remove(&task_id)
            .await
            .map(|_| json!({ "removed": task_id }))
            .map_err(|error| error.to_string())
    });
    string_to_cstr(envelope::<serde_json::Value>(output))
}

/// 重置任务的断点与终态，供移动端“重新下载/重试”重新进入 queued。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_reset(
    store_path: *const c_char,
    task_id: *const c_char,
) -> *mut c_char {
    let store_path = cstr_to_string(store_path);
    let task_id = cstr_to_string(task_id);
    let output = runtime().block_on(async {
        let store = open_store(&store_path);
        store
            .request_restart(&task_id)
            .await
            .map_err(|error| error.to_string())
            .and_then(|task| serde_json::to_value(task).map_err(|error| error.to_string()))
    });
    string_to_cstr(envelope::<serde_json::Value>(output))
}

fn open_store(store_path: &str) -> TaskStore {
    let trimmed = store_path.trim();
    if trimmed.is_empty() {
        TaskStore::new(default_store_path())
    } else {
        TaskStore::new(std::path::PathBuf::from(trimmed))
    }
}

fn request_from_payload(payload: &serde_json::Value) -> Result<DownloadRequest, String> {
    let source = payload
        .get("source")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "缺少 source 字段".to_string())?;
    let output_dir = payload
        .get("outputDir")
        .or_else(|| payload.get("output_dir"))
        .and_then(serde_json::Value::as_str)
        .map(std::path::PathBuf::from)
        .unwrap_or_else(default_store_path_dir);
    let mut request = DownloadRequest::new(source, output_dir);
    request.scheduled_at_ms = payload
        .get("scheduledAtMs")
        .or_else(|| payload.get("scheduled_at_ms"))
        .filter(|value| !value.is_null())
        .map(|value| {
            value
                .as_u64()
                .filter(|at| *at <= 253402300799000)
                .ok_or_else(|| "预约时间必须为有效的 UTC 毫秒整数".to_string())
        })
        .transpose()?;
    request.hls_audio_language = payload
        .get("hlsAudioLanguage")
        .or_else(|| payload.get("hls_audio_language"))
        .and_then(serde_json::Value::as_str)
        .filter(|value| !value.trim().is_empty())
        .map(|value| value.trim().to_string());
    let ids = ["taskId", "task_id", "id"]
        .iter()
        .filter_map(|key| payload.get(*key))
        .map(|value| {
            value
                .as_str()
                .filter(|id| !id.trim().is_empty())
                .ok_or_else(|| "任务 ID 必须是非空字符串".to_string())
        })
        .collect::<Result<Vec<_>, _>>()?;
    if ids.windows(2).any(|pair| pair[0] != pair[1]) {
        return Err("taskId/task_id/id 指向不同任务，拒绝导入".into());
    }
    if let Some(task_id) = payload
        .get("taskId")
        .or_else(|| payload.get("task_id"))
        .or_else(|| payload.get("id"))
        .and_then(serde_json::Value::as_str)
    {
        request.task_id = Some(task_id.to_string());
    }
    if let Some(name) = payload
        .get("fileName")
        .or_else(|| payload.get("file_name"))
        .and_then(serde_json::Value::as_str)
    {
        request.file_name = Some(name.to_string());
    }
    if let Some(reference) = payload
        .get("credentialRef")
        .or_else(|| payload.get("credential_ref"))
        .and_then(serde_json::Value::as_str)
    {
        request.credential_ref =
            fluxdown_core::normalize_credential_ref(Some(reference.to_string()));
    }
    if let Some(sha) = payload
        .get("expectedSha256")
        .or_else(|| payload.get("expected_sha256"))
        .and_then(serde_json::Value::as_str)
    {
        request.expected_sha256 = fluxdown_core::validate_sha256_text(sha)
            .map_err(|error| format!("SHA-256 无效: {error}"))
            .map(Some)?;
    }
    if let Some(indices) = payload
        .get("torrentFileIndices")
        .or_else(|| payload.get("torrent_file_indices"))
        .filter(|value| !value.is_null())
    {
        // 作者: long。非法选择不能被过滤成空数组；空数组代表全选，会意外扩大下载范围。
        request.torrent_file_indices = indices
            .as_array()
            .ok_or("Torrent 文件选择必须为数组")?
            .iter()
            .map(|value| {
                value
                    .as_u64()
                    .and_then(|value| usize::try_from(value).ok())
                    .ok_or("Torrent 文件编号必须为非负整数")
            })
            .collect::<Result<Vec<_>, _>>()?;
    }
    if let Some(name) = payload
        .get("torrentName")
        .or_else(|| payload.get("torrent_name"))
        .and_then(serde_json::Value::as_str)
    {
        request.torrent_name = Some(name.to_string());
    }
    if let Some(files) = payload
        .get("torrentFiles")
        .or_else(|| payload.get("torrent_files"))
        .and_then(serde_json::Value::as_array)
    {
        request.torrent_files = files
            .iter()
            .filter_map(|value| {
                let object = value.as_object()?;
                let index = object.get("index").and_then(serde_json::Value::as_u64)? as usize;
                let path = object.get("path").and_then(serde_json::Value::as_str)?;
                let name = object.get("name").and_then(serde_json::Value::as_str)?;
                let size = object.get("size").and_then(serde_json::Value::as_u64)?;
                let is_streamable = object
                    .get("isStreamable")
                    .or_else(|| object.get("is_streamable"))
                    .and_then(serde_json::Value::as_bool)
                    .unwrap_or(false);
                Some(TorrentFileMetadata {
                    index,
                    path: path.to_string(),
                    name: name.to_string(),
                    size,
                    is_streamable,
                })
            })
            .collect();
    }
    if let Some(limit) = payload
        .get("speedLimitMbps")
        .or_else(|| payload.get("speed_limit_mbps"))
        .and_then(serde_json::Value::as_f64)
    {
        request.speed_limit_mbps = Some(limit);
    }
    if let Some(index) = payload
        .get("hlsVariantIndex")
        .or_else(|| payload.get("hls_variant_index"))
        .and_then(serde_json::Value::as_u64)
    {
        request.hls_variant_index = Some(index as usize);
    }
    if let Some(keep_ts) = payload
        .get("hlsKeepTransportStream")
        .or_else(|| payload.get("hls_keep_transport_stream"))
        .and_then(serde_json::Value::as_bool)
    {
        request.hls_keep_transport_stream = Some(keep_ts);
    }
    Ok(request)
}

fn task_from_import_payload(
    payload: &serde_json::Value,
) -> Result<fluxdown_core::DownloadTask, String> {
    let request = request_from_payload(payload)?;
    let mut task = fluxdown_core::DownloadTask::from_request(request);
    task.queue_priority = payload
        .get("queuePriority")
        .or_else(|| payload.get("queue_priority"))
        .and_then(serde_json::Value::as_i64)
        .unwrap_or(0)
        .clamp(-1, 1) as i8;
    task.queue_order = payload
        .get("queueOrder")
        .or_else(|| payload.get("queue_order"))
        .and_then(serde_json::Value::as_i64)
        .unwrap_or(task.queue_order);
    if let Some(value) = payload
        .get("completedOutputPath")
        .or_else(|| payload.get("completed_output_path"))
        .filter(|value| !value.is_null())
    {
        let value = value.as_str().ok_or("完成产物路径必须是字符串")?;
        let path = std::path::PathBuf::from(value);
        // 作者: long。迁移必须保留实际产物位置，但不能允许导入记录把打开/分享引向保存目录之外。
        if value.contains('\\')
            || value.contains(':')
            || !path.components().all(|part| {
                matches!(
                    part,
                    std::path::Component::Normal(_) | std::path::Component::CurDir
                )
            })
        {
            return Err("完成产物路径必须是保存目录内的相对路径".into());
        }
        task.completed_output_path = Some(path);
    }
    task.revision = payload
        .get("revision")
        .and_then(serde_json::Value::as_u64)
        .unwrap_or(0);
    task.output_owner = payload
        .get("outputOwner")
        .or_else(|| payload.get("output_owner"))
        .and_then(serde_json::Value::as_str)
        .map(str::to_owned);
    task.scheduled_at_ms = payload
        .get("scheduledAtMs")
        .or_else(|| payload.get("scheduled_at_ms"))
        .and_then(serde_json::Value::as_u64)
        .or(task.scheduled_at_ms);
    if let Some(state) = payload.get("state").and_then(serde_json::Value::as_str) {
        task.state = match state {
            "queued" => DownloadState::Queued,
            "running" => DownloadState::Running,
            "paused" => DownloadState::Paused,
            "finished" => DownloadState::Finished,
            "failed" => DownloadState::Failed,
            "handed-off" | "handedOff" => DownloadState::HandedOff,
            other => return Err(format!("未知任务状态: {other}")),
        };
    }
    if let Some(value) = payload
        .get("downloadedBytes")
        .or_else(|| payload.get("downloaded_bytes"))
        .and_then(serde_json::Value::as_u64)
    {
        task.downloaded_bytes = value;
    }
    if let Some(value) = payload
        .get("totalBytes")
        .or_else(|| payload.get("total_bytes"))
    {
        task.total_bytes = value.as_u64();
    }
    if let Some(value) = payload
        .get("currentSpeedBytesPerSecond")
        .or_else(|| payload.get("current_speed_bytes_per_second"))
        .and_then(serde_json::Value::as_u64)
    {
        task.current_speed_bytes_per_second = value;
    }
    if let Some(value) = payload.get("error").and_then(serde_json::Value::as_str) {
        task.error = Some(value.to_string());
    }
    task.restart_pending = payload
        .get("restartPending")
        .or_else(|| payload.get("restart_pending"))
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(false);
    task.hls_pending_finalize = payload
        .get("hlsPendingFinalize")
        .or_else(|| payload.get("hls_pending_finalize"))
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(false);
    if let Some(value) = payload
        .get("createdAtMs")
        .or_else(|| payload.get("created_at_ms"))
        .and_then(serde_json::Value::as_u64)
    {
        task.created_at_ms = value as u128;
    }
    if let Some(value) = payload
        .get("updatedAtMs")
        .or_else(|| payload.get("updated_at_ms"))
        .and_then(serde_json::Value::as_u64)
    {
        task.updated_at_ms = value as u128;
    }
    task.queued_at_ms = payload
        .get("queuedAtMs")
        .or_else(|| payload.get("queued_at_ms"))
        .and_then(serde_json::Value::as_u64)
        .map(|value| value as u128);
    task.started_at_ms = payload
        .get("startedAtMs")
        .or_else(|| payload.get("started_at_ms"))
        .and_then(serde_json::Value::as_u64)
        .map(|value| value as u128);
    task.finished_at_ms = payload
        .get("finishedAtMs")
        .or_else(|| payload.get("finished_at_ms"))
        .and_then(serde_json::Value::as_u64)
        .map(|value| value as u128);
    task.handed_off_at_ms = payload
        .get("handedOffAtMs")
        .or_else(|| payload.get("handed_off_at_ms"))
        .and_then(serde_json::Value::as_u64)
        .map(|value| value as u128);
    if let Some(value) = payload
        .get("handoffBackend")
        .or_else(|| payload.get("handoff_backend"))
        .and_then(serde_json::Value::as_str)
    {
        task.handoff_backend =
            serde_json::from_value(serde_json::Value::String(value.to_string())).ok();
    }
    Ok(task)
}

fn queue_options_from_json(raw: &str) -> Result<(usize, QueueRunnerOptions), String> {
    let payload = if raw.trim().is_empty() {
        serde_json::Value::Object(serde_json::Map::new())
    } else {
        serde_json::from_str(raw).map_err(|error| format!("队列设置 JSON 无法解析: {error}"))?
    };
    let object = payload
        .as_object()
        .ok_or_else(|| "队列设置必须是 JSON 对象".to_string())?;
    let concurrency = object
        .get("concurrency")
        .and_then(serde_json::Value::as_u64)
        .unwrap_or(DEFAULT_QUEUE_CONCURRENCY as u64)
        .clamp(1, 30) as usize;
    let thread_count = object
        .get("threadCount")
        .and_then(serde_json::Value::as_u64)
        .unwrap_or(DEFAULT_DOWNLOAD_THREAD_COUNT as u64)
        .clamp(1, 32) as usize;
    let retry_attempts = object
        .get("retryAttempts")
        .and_then(serde_json::Value::as_u64)
        .unwrap_or(DEFAULT_RETRY_ATTEMPTS as u64)
        .min(10) as usize;
    let speed_limit_bps = object
        .get("speedLimitKbps")
        .and_then(serde_json::Value::as_f64)
        .filter(|value| value.is_finite() && *value > 0.0)
        .map(|value| (value * 1024.0).round().max(1.0) as u64);
    let sftp_known_hosts = object
        .get("sftpKnownHosts")
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(std::path::PathBuf::from);
    let runtime_credentials = object
        .get("runtimeCredentials")
        .and_then(serde_json::Value::as_object)
        .map(|values| {
            values
                .iter()
                .filter_map(|(task_id, value)| {
                    let value = value.as_object()?;
                    let username = value.get("username")?.as_str()?.trim();
                    let password = value.get("password")?.as_str()?;
                    if username.is_empty() {
                        return None;
                    }
                    Some((
                        task_id.clone(),
                        StoredCredential {
                            username: username.to_string(),
                            password: password.to_string(),
                        },
                    ))
                })
                .collect()
        })
        .unwrap_or_default();
    Ok((
        concurrency,
        QueueRunnerOptions {
            concurrency: Some(concurrency),
            wait_for_capacity: false,
            respect_schedule: object
                .get("respectSchedule")
                .and_then(serde_json::Value::as_bool)
                .unwrap_or(false),
            total_speed_limit_bps: speed_limit_bps,
            include_task_reports: object
                .get("includeTaskReports")
                .and_then(serde_json::Value::as_bool)
                .unwrap_or(true),
            // 作者: long。Flutter 的凭据快照仅覆盖本次允许的任务，私钥和后来加入的任务必须留给下一轮调度。
            task_ids: object
                .get("taskIds")
                .map(|value| {
                    value
                        .as_array()
                        .ok_or_else(|| "taskIds 必须是字符串数组".to_string())?
                        .iter()
                        .map(|id| {
                            id.as_str()
                                .filter(|id| !id.trim().is_empty())
                                .map(str::to_string)
                                .ok_or_else(|| "taskIds 含无效任务 ID".to_string())
                        })
                        .collect::<Result<std::collections::HashSet<_>, _>>()
                })
                .transpose()?,
            retry_attempts,
            download: DownloadOptions::new(thread_count, speed_limit_bps)
                .with_hls_native_finalize(
                    object
                        .get("hlsNativeFinalize")
                        .and_then(serde_json::Value::as_bool)
                        .unwrap_or(false),
                )
                .with_sftp_known_hosts(sftp_known_hosts)
                .with_runtime_credentials(runtime_credentials),
            restart_existing: false,
        },
    ))
}

fn default_store_path_dir() -> std::path::PathBuf {
    default_store_path()
        .parent()
        .map(std::path::Path::to_path_buf)
        .unwrap_or_else(default_store_path)
}

/// FFI 层版本号，供绑定层做兼容性自检。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_version() -> *mut c_char {
    string_to_cstr(env!("CARGO_PKG_VERSION").to_string())
}

/// FFI 层 ABI 标记，移动端可先用它探测动态库可用性。
#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_ffi_abi() -> c_int {
    1
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        ffi::{CStr, CString},
        fs, thread,
        time::{SystemTime, UNIX_EPOCH},
    };

    #[test]
    fn terminal_expiry_does_not_keep_forgotten_reports_alive() {
        let state = Arc::new(StdMutex::new(AsyncRunState::Finished(json!({"tasks": []}))));
        let weak = Arc::downgrade(&state);
        expire_completed_run(&state);
        drop(state);
        assert!(weak.upgrade().is_none());
    }

    #[test]
    fn invalid_file_selection_is_rejected_instead_of_becoming_select_all() {
        for indices in [json!([-1]), json!(["1"]), json!("1"), json!([1.5])] {
            assert!(request_from_payload(&json!({"source":"magnet:?xt=urn:btih:0123456789012345678901234567890123456789", "torrentFileIndices":indices})).is_err());
        }
        assert!(
            request_from_payload(
                &json!({"source":"https://example.test/a", "torrentFileIndices":null})
            )
            .is_ok()
        );
        assert_eq!(
            request_from_payload(
                &json!({"source":"https://example.test/a.torrent", "torrentFileIndices":[0,2]})
            )
            .unwrap()
            .torrent_file_indices,
            vec![0, 2]
        );
    }

    #[test]
    fn queue_add_maps_hls_options_from_camel_case_payload() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("system clock before unix epoch")
            .as_nanos();
        let root = std::env::temp_dir().join(format!("fluxdown-ffi-hls-{suffix}"));
        fs::create_dir_all(&root).expect("create temporary queue directory");
        let store = CString::new(root.join("queue.json").to_string_lossy().as_bytes())
            .expect("queue path contains no NUL");
        let payload = CString::new(
            r#"{"source":"https://example.com/master.m3u8","outputDir":"/tmp/downloads","credentialRef":" office-sftp ","torrentName":"bundle","torrentFiles":[{"index":1,"path":"bundle/video.mp4","name":"video.mp4","size":42,"isStreamable":true}],"hlsVariantIndex":2,"hlsKeepTransportStream":true}"#,
        )
        .expect("payload contains no NUL");

        // 作者: long
        // 通过真实 C ABI 调用验证移动端字段命名能保存到 Rust 队列，防止跨语言边界静默丢配置。
        let pointer = fluxdown_queue_add(store.as_ptr(), payload.as_ptr());
        assert!(!pointer.is_null());
        let response = unsafe { CStr::from_ptr(pointer) }
            .to_str()
            .expect("FFI response is UTF-8");
        let value: serde_json::Value = serde_json::from_str(response).expect("valid response JSON");
        assert_eq!(value["ok"], true);
        assert_eq!(value["data"]["hls_variant_index"], 2);
        assert_eq!(value["data"]["hls_keep_transport_stream"], true);
        assert_eq!(value["data"]["credential_ref"], "office-sftp");
        assert_eq!(value["data"]["torrent_name"], "bundle");
        assert_eq!(value["data"]["torrent_files"][0]["name"], "video.mp4");
        fluxdown_string_free(pointer);

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn queue_upsert_imports_full_mobile_task_without_duplicates() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("system clock before unix epoch")
            .as_nanos();
        let root = std::env::temp_dir().join(format!("fluxdown-ffi-upsert-{suffix}"));
        fs::create_dir_all(&root).expect("create temporary queue directory");
        let store = CString::new(root.join("queue.json").to_string_lossy().as_bytes())
            .expect("queue path contains no NUL");
        // 作者: long。路径交给 JSON 编码器转义，避免 Windows 反斜杠让请求在进入队列前就失败。
        let payload = CString::new(
            serde_json::json!({
                "taskId": "mobile-task-42",
                "source": "https://example.com/bundle.m3u8",
                "outputDir": root.to_string_lossy(),
                "fileName": "bundle.mp4",
                "state": "paused",
                "downloadedBytes": 42,
                "totalBytes": 100,
                "currentSpeedBytesPerSecond": 7,
                "createdAtMs": 1000,
                "updatedAtMs": 2000,
                "startedAtMs": 1500,
                "torrentName": "bundle",
                "torrentFiles": [{
                    "index": 0, "path": "bundle/a.mp4", "name": "a.mp4",
                    "size": 100, "isStreamable": true
                }],
                "hlsVariantIndex": 2,
                "hlsKeepTransportStream": true
            })
            .to_string(),
        )
        .expect("payload contains no NUL");

        // 作者: long
        // 导入后再次写入同一 ID 只能更新原任务，不能在 native 队列中生成重复任务。
        let first = fluxdown_queue_upsert(store.as_ptr(), payload.as_ptr());
        let first_value: serde_json::Value =
            serde_json::from_slice(unsafe { CStr::from_ptr(first) }.to_bytes())
                .expect("valid first upsert JSON");
        fluxdown_string_free(first);
        assert_eq!(first_value["ok"], true, "{first_value}");
        let second = fluxdown_queue_upsert(store.as_ptr(), payload.as_ptr());
        let response = unsafe { CStr::from_ptr(second) }
            .to_str()
            .expect("FFI response is UTF-8");
        let value: serde_json::Value = serde_json::from_str(response).expect("valid response JSON");
        assert_eq!(value["ok"], true, "{value}");
        assert_eq!(value["data"]["state"], "paused");
        assert_eq!(value["data"]["downloaded_bytes"], 42);
        assert_eq!(value["data"]["created_at_ms"], 1000);
        assert_eq!(value["data"]["torrent_files"][0]["name"], "a.mp4");
        fluxdown_string_free(second);

        let listed = fluxdown_queue_list(store.as_ptr());
        let listed_value = unsafe { CStr::from_ptr(listed) }
            .to_str()
            .expect("list response is UTF-8");
        let listed_json: serde_json::Value =
            serde_json::from_str(listed_value).expect("valid list JSON");
        assert_eq!(
            listed_json["data"].as_array().map(|items| items.len()),
            Some(1)
        );
        fluxdown_string_free(listed);
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn import_preserves_safe_completed_output_path() {
        for field in ["completedOutputPath", "completed_output_path"] {
            let mut payload = serde_json::json!({"source":"https://example.test/file.bin", "outputDir":"/tmp", "state":"finished"});
            payload[field] = serde_json::json!("bundle/sub/file.bin");
            assert_eq!(
                task_from_import_payload(&payload)
                    .unwrap()
                    .completed_output_path,
                Some(std::path::PathBuf::from("bundle/sub/file.bin"))
            );
            for path in [
                "../other.bin",
                "/tmp/other.bin",
                "C:\\other.bin",
                "..\\other.bin",
            ] {
                payload[field] = serde_json::json!(path);
                assert!(task_from_import_payload(&payload).is_err(), "{path}");
            }
            for path in ["", "."] {
                // 作者: long。多文件产物可能就是保存根目录，空相对路径和点路径必须保持可迁移。
                payload[field] = serde_json::json!(path);
                assert!(task_from_import_payload(&payload).is_ok());
            }
        }
    }

    #[test]
    fn canonical_queue_json_round_trip_preserves_id_and_rejects_conflicting_aliases() {
        let root = tempfile::tempdir().unwrap();
        let store = CString::new(root.path().join("queue.json").to_str().unwrap()).unwrap();
        let payload = CString::new(r#"{"id":"canonical-42","source":"https://example.test/file.bin","output_dir":"/tmp","state":"paused"}"#).unwrap();
        for _ in 0..2 {
            let output = fluxdown_queue_upsert(store.as_ptr(), payload.as_ptr());
            let value: serde_json::Value =
                serde_json::from_str(unsafe { CStr::from_ptr(output) }.to_str().unwrap()).unwrap();
            assert_eq!(value["ok"], true);
            assert_eq!(value["data"]["id"], "canonical-42");
            fluxdown_string_free(output);
        }
        let output = fluxdown_queue_list(store.as_ptr());
        let value: serde_json::Value =
            serde_json::from_str(unsafe { CStr::from_ptr(output) }.to_str().unwrap()).unwrap();
        assert_eq!(value["data"].as_array().unwrap().len(), 1);
        fluxdown_string_free(output);
        assert!(
            request_from_payload(&json!({"id":"a","taskId":"b","source":"https://example.test/a"}))
                .is_err()
        );
    }

    #[test]
    fn native_queue_allowlist_distinguishes_empty_from_unrestricted() {
        assert!(
            queue_options_from_json("{}")
                .unwrap()
                .1
                .include_task_reports
        );
        assert!(
            !queue_options_from_json(r#"{"includeTaskReports":false}"#)
                .unwrap()
                .1
                .include_task_reports
        );
        let (_, options) =
            queue_options_from_json(r#"{"taskIds":["http-1"],"concurrency":1}"#).unwrap();
        assert_eq!(
            options.task_ids.unwrap(),
            ["http-1".to_string()].into_iter().collect()
        );
        assert_eq!(options.concurrency, Some(1));
        assert!(
            queue_options_from_json(r#"{"taskIds":[]}"#)
                .unwrap()
                .1
                .task_ids
                .unwrap()
                .is_empty()
        );
        assert!(queue_options_from_json("{}").unwrap().1.task_ids.is_none());
        assert!(queue_options_from_json(r#"{"taskIds":[1]}"#).is_err());
    }

    #[test]
    fn queue_upsert_preserves_handoff_state_and_metadata() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("system clock before unix epoch")
            .as_nanos();
        let root = std::env::temp_dir().join(format!("fluxdown-ffi-handoff-{suffix}"));
        fs::create_dir_all(&root).expect("create temporary queue directory");
        let store = CString::new(root.join("queue.json").to_string_lossy().as_bytes())
            .expect("queue path contains no NUL");
        let payload = CString::new(
            serde_json::json!({
                "taskId": "ed2k-task",
                "source": "ed2k://|file|example.iso|123|ABCDEF|/",
                "outputDir": root.to_string_lossy(),
                "state": "handedOff",
                "handoffBackend": "system-handoff",
                "handedOffAtMs": 1234
            })
            .to_string(),
        )
        .expect("payload contains no NUL");

        let pointer = fluxdown_queue_upsert(store.as_ptr(), payload.as_ptr());
        let response = unsafe { CStr::from_ptr(pointer) }
            .to_str()
            .expect("FFI response is UTF-8");
        let value: serde_json::Value = serde_json::from_str(response).expect("valid response JSON");
        assert_eq!(value["ok"], true, "{value}");
        assert_eq!(value["data"]["state"], "handed-off");
        assert_eq!(value["data"]["handoff_backend"], "system-handoff");
        assert_eq!(value["data"]["handed_off_at_ms"], 1234);
        fluxdown_string_free(pointer);

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn async_queue_run_exposes_terminal_status() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("system clock before unix epoch")
            .as_nanos();
        let root = std::env::temp_dir().join(format!("fluxdown-ffi-async-{suffix}"));
        fs::create_dir_all(&root).expect("create temporary queue directory");
        let store = CString::new(root.join("queue.json").to_string_lossy().as_bytes())
            .expect("queue path contains no NUL");
        let task_id = CString::new("missing-task").expect("task id contains no NUL");

        // 作者: long
        // 以不存在任务验证异步句柄会从 running 收敛到 failed，避免只验证“能返回句柄”而漏掉后台错误。
        let start = fluxdown_queue_run_async(store.as_ptr(), task_id.as_ptr());
        let start_value = unsafe { CStr::from_ptr(start) }
            .to_str()
            .expect("async start response is UTF-8");
        let start_json: serde_json::Value =
            serde_json::from_str(start_value).expect("valid start JSON");
        let run_id = start_json["data"]["runId"]
            .as_str()
            .expect("run id is present")
            .to_string();
        fluxdown_string_free(start);

        let run_id_c = CString::new(run_id.clone()).expect("run id contains no NUL");
        for _ in 0..100 {
            let status = fluxdown_queue_run_status(run_id_c.as_ptr());
            let status_value = unsafe { CStr::from_ptr(status) }
                .to_str()
                .expect("async status response is UTF-8");
            let status_json: serde_json::Value =
                serde_json::from_str(status_value).expect("valid status JSON");
            fluxdown_string_free(status);
            if status_json["data"]["state"] == "failed" {
                assert!(
                    status_json["data"]["error"]
                        .as_str()
                        .unwrap_or_default()
                        .contains("missing-task")
                );
                let forgotten = fluxdown_queue_run_forget(run_id_c.as_ptr());
                fluxdown_string_free(forgotten);
                let _ = fs::remove_dir_all(root);
                return;
            }
            thread::sleep(std::time::Duration::from_millis(5));
        }

        let _ = fs::remove_dir_all(root);
        panic!("async queue run did not reach a terminal state");
    }

    #[test]
    fn async_torrent_details_reads_local_file_metadata() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("system clock before unix epoch")
            .as_nanos();
        let root = std::env::temp_dir().join(format!("fluxdown-ffi-details-{suffix}"));
        fs::create_dir_all(&root).expect("create temporary details directory");
        let torrent_path = root.join("测试.torrent");
        fs::write(
            &torrent_path,
            b"d4:infod5:filesld6:lengthi10e10:path.utf-8l10:\xe8\xa7\x86\xe9\xa2\x91.mp4eee10:name.utf-8\
12:\xe6\xb5\x8b\xe8\xaf\x95\xe8\xb5\x84\xe6\xba\x90ee",
        )
        .expect("write torrent fixture");
        let source = CString::new(torrent_path.to_string_lossy().as_bytes())
            .expect("source path contains no NUL");
        let empty_task = CString::new("").expect("empty task id contains no NUL");

        let start = fluxdown_torrent_details_async(source.as_ptr(), empty_task.as_ptr());
        let start_value = unsafe { CStr::from_ptr(start) }
            .to_str()
            .expect("async details response is UTF-8");
        let start_json: serde_json::Value =
            serde_json::from_str(start_value).expect("valid async details JSON");
        let run_id = start_json["data"]["runId"]
            .as_str()
            .expect("details run id is present")
            .to_string();
        fluxdown_string_free(start);

        let run_id_c = CString::new(run_id).expect("run id contains no NUL");
        for _ in 0..100 {
            let status = fluxdown_queue_run_status(run_id_c.as_ptr());
            let status_value = unsafe { CStr::from_ptr(status) }
                .to_str()
                .expect("details status is UTF-8");
            let status_json: serde_json::Value =
                serde_json::from_str(status_value).expect("valid details status JSON");
            fluxdown_string_free(status);
            match status_json["data"]["state"].as_str() {
                Some("finished") => {
                    assert_eq!(status_json["data"]["report"]["name"], "测试资源");
                    assert_eq!(
                        status_json["data"]["report"]["files"][0]["path"],
                        "视频.mp4"
                    );
                    let forgotten = fluxdown_queue_run_forget(run_id_c.as_ptr());
                    fluxdown_string_free(forgotten);
                    let _ = fs::remove_dir_all(root);
                    return;
                }
                Some("failed") => panic!("metadata details failed: {status_json}"),
                _ => thread::sleep(std::time::Duration::from_millis(5)),
            }
        }

        let _ = fs::remove_dir_all(root);
        panic!("async torrent details did not reach a terminal state");
    }

    #[test]
    fn queue_pause_and_resume_update_task_state() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("system clock before unix epoch")
            .as_nanos();
        let root = std::env::temp_dir().join(format!("fluxdown-ffi-pause-{suffix}"));
        fs::create_dir_all(&root).expect("create temporary queue directory");
        let store = CString::new(root.join("queue.json").to_string_lossy().as_bytes())
            .expect("queue path contains no NUL");
        let payload = CString::new(
            serde_json::json!({
                "source": "https://example.com/file.bin",
                "outputDir": root.to_string_lossy()
            })
            .to_string(),
        )
        .expect("payload contains no NUL");
        let added = fluxdown_queue_add(store.as_ptr(), payload.as_ptr());
        let added_value = unsafe { CStr::from_ptr(added) }
            .to_str()
            .expect("add response is UTF-8");
        let added_json: serde_json::Value =
            serde_json::from_str(added_value).expect("valid add JSON");
        assert_eq!(added_json["ok"], true, "{added_json}");
        let task_id = CString::new(added_json["data"]["id"].as_str().expect("task id")).unwrap();
        fluxdown_string_free(added);

        let paused = fluxdown_queue_pause(store.as_ptr(), task_id.as_ptr());
        let paused_value = unsafe { CStr::from_ptr(paused) }
            .to_str()
            .expect("pause response is UTF-8");
        let paused_json: serde_json::Value =
            serde_json::from_str(paused_value).expect("valid pause JSON");
        assert_eq!(paused_json["data"]["state"], "paused");
        fluxdown_string_free(paused);

        let resumed = fluxdown_queue_resume(store.as_ptr(), task_id.as_ptr());
        let resumed_value = unsafe { CStr::from_ptr(resumed) }
            .to_str()
            .expect("resume response is UTF-8");
        let resumed_json: serde_json::Value =
            serde_json::from_str(resumed_value).expect("valid resume JSON");
        assert_eq!(resumed_json["data"]["state"], "queued");
        fluxdown_string_free(resumed);
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn queue_reset_and_remove_update_task_store() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("system clock before unix epoch")
            .as_nanos();
        let root = std::env::temp_dir().join(format!("fluxdown-ffi-reset-{suffix}"));
        fs::create_dir_all(&root).expect("create temporary queue directory");
        let store = CString::new(root.join("queue.json").to_string_lossy().as_bytes())
            .expect("queue path contains no NUL");
        let payload = CString::new(
            serde_json::json!({
                "source": "https://example.com/file.bin",
                "outputDir": root.to_string_lossy()
            })
            .to_string(),
        )
        .expect("payload contains no NUL");
        let added = fluxdown_queue_add(store.as_ptr(), payload.as_ptr());
        let added_value = unsafe { CStr::from_ptr(added) }
            .to_str()
            .expect("add response is UTF-8");
        let added_json: serde_json::Value =
            serde_json::from_str(added_value).expect("valid add JSON");
        assert_eq!(added_json["ok"], true, "{added_json}");
        let task_id = CString::new(added_json["data"]["id"].as_str().expect("task id")).unwrap();
        fluxdown_string_free(added);

        let paused = fluxdown_queue_pause(store.as_ptr(), task_id.as_ptr());
        fluxdown_string_free(paused);
        let reset = fluxdown_queue_reset(store.as_ptr(), task_id.as_ptr());
        let reset_value = unsafe { CStr::from_ptr(reset) }
            .to_str()
            .expect("reset response is UTF-8");
        let reset_json: serde_json::Value =
            serde_json::from_str(reset_value).expect("valid reset JSON");
        assert_eq!(reset_json["data"]["state"], "queued");
        assert_eq!(reset_json["data"]["downloaded_bytes"], 0);
        fluxdown_string_free(reset);

        let removed = fluxdown_queue_remove(store.as_ptr(), task_id.as_ptr());
        let removed_value = unsafe { CStr::from_ptr(removed) }
            .to_str()
            .expect("remove response is UTF-8");
        let removed_json: serde_json::Value =
            serde_json::from_str(removed_value).expect("valid remove JSON");
        assert_eq!(removed_json["data"]["removed"], task_id.to_str().unwrap());
        fluxdown_string_free(removed);
        let listed = fluxdown_queue_list(store.as_ptr());
        let listed_value = unsafe { CStr::from_ptr(listed) }
            .to_str()
            .expect("list response is UTF-8");
        let listed_json: serde_json::Value =
            serde_json::from_str(listed_value).expect("valid list JSON");
        assert_eq!(
            listed_json["data"].as_array().map(|items| items.len()),
            Some(0)
        );
        fluxdown_string_free(listed);
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn queue_options_parse_mobile_settings_with_bounds() {
        let (concurrency, options) = queue_options_from_json(
            r#"{"concurrency":99,"threadCount":0,"retryAttempts":99,"speedLimitKbps":2.5}"#,
        )
        .expect("valid options JSON");
        assert_eq!(concurrency, 30);
        assert_eq!(options.download.thread_count, 1);
        assert_eq!(options.retry_attempts, 10);
        assert_eq!(options.download.speed_limit_bps, Some(2560));
    }

    #[test]
    fn queue_options_keep_mobile_credentials_transient() {
        let (_, options) = queue_options_from_json(
            r#"{"runtimeCredentials":{"task-1":{"username":"alice","password":"secret-pass"}}}"#,
        )
        .unwrap();
        let credential = options
            .download
            .runtime_credentials
            .get("task-1")
            .expect("runtime credential");
        assert_eq!(credential.username, "alice");
        assert_eq!(credential.password, "secret-pass");
        let serialized = serde_json::to_string(&options.download).unwrap();
        assert!(!serialized.contains("secret-pass"));
    }

    #[test]
    fn queue_options_parse_sftp_known_hosts_path() {
        let (_, options) =
            queue_options_from_json(r#"{"sftpKnownHosts":"  /tmp/fluxdown/known_hosts  "}"#)
                .expect("valid options JSON");
        assert_eq!(
            options.download.sftp_known_hosts,
            Some(std::path::PathBuf::from("/tmp/fluxdown/known_hosts"))
        );

        let (_, empty) = queue_options_from_json(r#"{"sftpKnownHosts":"  "}"#)
            .expect("empty known_hosts is valid compatibility input");
        assert_eq!(empty.download.sftp_known_hosts, None);
    }

    #[test]
    fn native_hls_finalize_is_opt_in_and_pending_phase_survives_import() {
        let (_, defaults) = queue_options_from_json("{}").unwrap();
        assert!(!defaults.download.hls_native_finalize);
        let (_, mobile) = queue_options_from_json(r#"{"hlsNativeFinalize":true}"#).unwrap();
        assert!(mobile.download.hls_native_finalize);
        let payload = serde_json::json!({"source":"https://example.test/video.m3u8", "outputDir":"/tmp", "hlsPendingFinalize":true});
        let task = task_from_import_payload(&payload).unwrap();
        assert!(task.hls_pending_finalize);
    }

    #[test]
    fn async_queue_run_queued_returns_empty_queue_report() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("system clock before unix epoch")
            .as_nanos();
        let root = std::env::temp_dir().join(format!("fluxdown-ffi-queued-{suffix}"));
        fs::create_dir_all(&root).expect("create temporary queue directory");
        let store = CString::new(root.join("queue.json").to_string_lossy().as_bytes())
            .expect("queue path contains no NUL");
        let options = CString::new(
            r#"{"concurrency":2,"threadCount":4,"retryAttempts":1,"speedLimitKbps":0}"#,
        )
        .expect("options contain no NUL");
        let start = fluxdown_queue_run_queued_async(store.as_ptr(), options.as_ptr());
        let start_value = unsafe { CStr::from_ptr(start) }
            .to_str()
            .expect("async queue response is UTF-8");
        let start_json: serde_json::Value =
            serde_json::from_str(start_value).expect("valid queue JSON");
        let run_id = start_json["data"]["runId"]
            .as_str()
            .expect("run id is present")
            .to_string();
        fluxdown_string_free(start);

        let duplicate = fluxdown_queue_run_queued_async(store.as_ptr(), options.as_ptr());
        let duplicate_value = unsafe { CStr::from_ptr(duplicate) }
            .to_str()
            .expect("duplicate response is UTF-8");
        let duplicate_json: serde_json::Value =
            serde_json::from_str(duplicate_value).expect("valid duplicate JSON");
        assert_eq!(duplicate_json["ok"], false);
        fluxdown_string_free(duplicate);

        let run_id_c = CString::new(run_id).expect("run id contains no NUL");
        for _ in 0..100 {
            let status = fluxdown_queue_run_status(run_id_c.as_ptr());
            let status_value = unsafe { CStr::from_ptr(status) }
                .to_str()
                .expect("async status response is UTF-8");
            let status_json: serde_json::Value =
                serde_json::from_str(status_value).expect("valid status JSON");
            fluxdown_string_free(status);
            if status_json["data"]["state"] == "finished" {
                assert_eq!(status_json["data"]["report"]["total_queued"], 0);
                let forgotten = fluxdown_queue_run_forget(run_id_c.as_ptr());
                fluxdown_string_free(forgotten);
                let _ = fs::remove_dir_all(root);
                return;
            }
            thread::sleep(std::time::Duration::from_millis(5));
        }

        let _ = fs::remove_dir_all(root);
        panic!("async queued run did not reach a terminal state");
    }
}
