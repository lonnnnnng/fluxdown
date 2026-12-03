use fluxdown_core::{DownloadRequest, DownloadState, TaskStore};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::io::{ErrorKind, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::process::{Child, Command, Output, Stdio};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};
use std::thread;
use std::time::{Duration, Instant};

fn wait_for_cli_output(mut child: Child, timeout: Duration) -> Output {
    let deadline = Instant::now() + timeout;
    loop {
        if child.try_wait().unwrap().is_some() {
            return child.wait_with_output().unwrap();
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let output = child.wait_with_output().unwrap();
            panic!(
                "CLI process timed out; stdout: {}; stderr: {}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
        }
        thread::sleep(Duration::from_millis(50));
    }
}

fn list_task(store_path: &std::path::Path, task_id: &str) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "list"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let tasks: Value = serde_json::from_slice(&output.stdout).unwrap();
    tasks
        .as_array()
        .unwrap()
        .iter()
        .find(|task| task["id"] == task_id)
        .cloned()
        .unwrap_or_else(|| panic!("task {task_id} not found in list output"))
}

#[test]
fn watch_emits_ndjson_snapshot_and_changed_task_without_url_password() {
    use std::io::BufRead;
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("queue.json");
    let mut watch = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            path.to_str().unwrap(),
            "watch",
            "--interval-ms",
            "100",
            "--count",
            "12",
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut lines = std::io::BufReader::new(watch.stdout.take().unwrap());
    let mut first = String::new();
    lines.read_line(&mut first).unwrap();
    let snapshot: Value = serde_json::from_str(&first).unwrap();
    assert_eq!(snapshot["event"], "snapshot");
    let add = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            path.to_str().unwrap(),
            "add",
            "https://user:password@example.test/file",
        ])
        .output()
        .unwrap();
    assert!(add.status.success());
    let mut changed = String::new();
    lines.read_line(&mut changed).unwrap();
    let delta: Value = serde_json::from_str(&changed).unwrap();
    assert_eq!(delta["event"], "delta");
    assert_eq!(delta["tasks"].as_array().unwrap().len(), 1);
    assert!(!changed.contains("password"));
    assert!(
        wait_for_cli_output(watch, Duration::from_secs(10))
            .status
            .success()
    );
}

fn list_tasks(store_path: &std::path::Path) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "list"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn add_pins_local_paths_and_start_from_another_directory_keeps_destination() {
    let root = tempfile::tempdir().unwrap();
    let a = root.path().canonicalize().unwrap().join("a");
    let b = root.path().canonicalize().unwrap().join("b");
    std::fs::create_dir(&a).unwrap();
    std::fs::create_dir(&b).unwrap();
    let store = root.path().join("queue.json");
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/file.bin", listener.local_addr().unwrap());
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut request = [0; 4096];
        stream.read(&mut request).unwrap();
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nDATA")
            .unwrap();
    });
    let add = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .current_dir(&a)
        .args(["--store", store.to_str().unwrap(), "add", &url])
        .output()
        .unwrap();
    assert!(
        add.status.success(),
        "{}",
        String::from_utf8_lossy(&add.stderr)
    );
    let task: Value = serde_json::from_slice(&add.stdout).unwrap();
    let stored_dir = std::path::Path::new(task["output_dir"].as_str().unwrap());
    assert!(stored_dir.is_absolute());
    assert_eq!(stored_dir.canonicalize().unwrap(), a);
    let run = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .current_dir(&b)
        .args([
            "--store",
            store.to_str().unwrap(),
            "start",
            task["id"].as_str().unwrap(),
            "--threads",
            "1",
            "--retry-attempts",
            "0",
        ])
        .output()
        .unwrap();
    assert!(
        run.status.success(),
        "{}",
        String::from_utf8_lossy(&run.stderr)
    );
    server.join().unwrap();
    assert_eq!(std::fs::read(a.join("file.bin")).unwrap(), b"DATA");
    assert!(!b.join("file.bin").exists());
    let add = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .current_dir(&a)
        .args([
            "--store",
            store.to_str().unwrap(),
            "add",
            "local.torrent",
            "--output",
            "not-created",
        ])
        .output()
        .unwrap();
    assert!(add.status.success());
    let task: Value = serde_json::from_slice(&add.stdout).unwrap();
    // 作者: long。Windows 的普通路径与扩展长度路径可指向相同目录；未创建的末级只比较名称。
    for (key, name) in [("source", "local.torrent"), ("output_dir", "not-created")] {
        let stored = std::path::Path::new(task[key].as_str().unwrap());
        assert!(stored.is_absolute());
        assert_eq!(stored.file_name().unwrap(), name);
        assert_eq!(stored.parent().unwrap().canonicalize().unwrap(), a);
    }
}

#[tokio::test]
async fn run_defers_unbound_future_task_but_still_checks_due_paths() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("queue.json");
    let store = TaskStore::new(&path);
    let mut later = DownloadRequest::new("https://example.invalid/later.bin", ".");
    later.scheduled_at_ms = Some(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis() as u64
            + 86_400_000,
    );
    let later = store.enqueue(later).await.unwrap();
    let server = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = server.local_addr().unwrap();
    server.set_nonblocking(true).unwrap();
    let active = store
        .enqueue(DownloadRequest::new(
            format!("http://{addr}/now.bin"),
            root.path(),
        ))
        .await
        .unwrap();
    let child = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", path.to_str().unwrap(), "run", "--threads", "1"])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let done = stop.clone();
    let worker = thread::spawn(move || {
        while !done.load(Ordering::Relaxed) {
            if let Ok((mut socket, _)) = server.accept() {
                let mut req = [0; 2048];
                let _ = socket.read(&mut req);
                let _ = socket.write_all(
                    b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nnow",
                );
            } else {
                thread::sleep(Duration::from_millis(5));
            }
        }
    });
    let out = wait_for_cli_output(child, Duration::from_secs(10));
    stop.store(true, Ordering::Relaxed);
    worker.join().unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(
        store.get(&active.id).await.unwrap().state,
        DownloadState::Finished
    );
    assert_eq!(
        store.get(&later.id).await.unwrap().state,
        DownloadState::Queued
    );
    assert_eq!(std::fs::read(root.path().join("now.bin")).unwrap(), b"now");
}

#[tokio::test]
async fn legacy_relative_task_can_edit_schedule_and_explicitly_bind_without_losing_progress() {
    let root = tempfile::tempdir().unwrap();
    let store_path = root.path().join("queue.json");
    let store = TaskStore::new(&store_path);
    let task = store
        .enqueue(DownloadRequest::new("https://example.test/file.bin", "."))
        .await
        .unwrap();
    let mut task = store
        .set_state(&task.id, DownloadState::Running)
        .await
        .unwrap();
    task.downloaded_bytes = 12;
    task.state = DownloadState::Failed;
    store.update(task.clone()).await.unwrap();
    let edit = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "edit",
            &task.id,
            "--clear-schedule",
        ])
        .output()
        .unwrap();
    assert!(
        edit.status.success(),
        "{}",
        String::from_utf8_lossy(&edit.stderr)
    );
    assert_eq!(store.get(&task.id).await.unwrap().downloaded_bytes, 12);
    let start = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "start", &task.id])
        .output()
        .unwrap();
    assert!(!start.status.success());
    assert!(String::from_utf8_lossy(&start.stderr).contains("bind-paths"));
    let bind = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "bind-paths",
            &task.id,
            "--base-dir",
            root.path().to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        bind.status.success(),
        "{}",
        String::from_utf8_lossy(&bind.stderr)
    );
    let bound = store.get(&task.id).await.unwrap();
    assert_eq!(bound.output_dir, root.path());
    assert_eq!(bound.downloaded_bytes, 12);
}

#[test]
fn queue_writes_wait_for_cross_process_lock() {
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let lock = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(temp_dir.path().join("queue.json.lock"))
        .unwrap();
    lock.lock().unwrap();

    // 作者: long
    // 持锁进程模拟尚未提交的进度写入；另一个 CLI 必须等它提交，不能用旧快照覆盖队列。
    let mut child = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            "https://example.com/locked.bin",
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    thread::sleep(Duration::from_secs(2));
    let early_status = child.try_wait().unwrap();
    let wrote_without_lock = store_path.exists();
    lock.unlock().unwrap();
    let output = wait_for_cli_output(child, Duration::from_secs(20));

    assert!(
        early_status.is_none(),
        "queue writer did not wait for the other process"
    );
    assert!(
        !wrote_without_lock,
        "queue changed while another process held its write lock"
    );
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(list_tasks(&store_path).as_array().unwrap().len(), 1);
}

#[test]
fn concurrent_cli_adds_preserve_every_task() {
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    // 作者: long
    // 多个 CLI 同时读改写同一个文件时，原子替换本身无法防止任务丢失；每个进程新增的任务都必须保留。
    let children = (0..16)
        .map(|index| {
            Command::new(env!("CARGO_BIN_EXE_fluxdown"))
                .args([
                    "--store",
                    store_path.to_str().unwrap(),
                    "add",
                    &format!("https://example.com/concurrent-{index}.bin"),
                ])
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .unwrap()
        })
        .collect::<Vec<_>>();
    for child in children {
        let output = wait_for_cli_output(child, Duration::from_secs(20));
        assert!(
            output.status.success(),
            "stderr: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    let tasks = list_tasks(&store_path);
    let sources = tasks
        .as_array()
        .unwrap()
        .iter()
        .map(|task| task["source"].as_str().unwrap())
        .collect::<std::collections::BTreeSet<_>>();
    assert_eq!(
        sources.len(),
        16,
        "concurrent writers lost queued tasks: {tasks}"
    );
}

#[cfg(target_os = "macos")]
#[test]
fn queue_commands_use_macos_native_default_store_path() {
    let temp_dir = tempfile::tempdir().unwrap();
    let home_dir = temp_dir.path().join("home");
    let downloads_dir = temp_dir.path().join("downloads");
    let native_store = home_dir
        .join("Library")
        .join("Application Support")
        .join("FluxDown")
        .join("queue.json");
    let legacy_store = home_dir
        .join(".local")
        .join("share")
        .join("fluxdown")
        .join("queue.json");

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .env("HOME", &home_dir)
        .env_remove("XDG_DATA_HOME")
        .args([
            "add",
            "http://127.0.0.1:9/native-store.bin",
            "--output",
            downloads_dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );

    // 作者: long
    // macOS CLI 默认队列应落在 Application Support，避免桌面端和命令行继续分裂到旧 Unix 路径。
    assert!(native_store.exists(), "missing {}", native_store.display());
    assert!(
        !legacy_store.exists(),
        "new CLI task should not create legacy store {}",
        legacy_store.display()
    );

    let list_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .env("HOME", &home_dir)
        .env_remove("XDG_DATA_HOME")
        .args(["list"])
        .output()
        .unwrap();
    assert!(
        list_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&list_output.stderr)
    );
    let listed: Value = serde_json::from_slice(&list_output.stdout).unwrap();
    assert_eq!(listed.as_array().unwrap().len(), 1);
    assert_eq!(listed[0]["state"], "queued");
    assert_eq!(listed[0]["source"], "http://127.0.0.1:9/native-store.bin");
}

#[cfg(target_os = "macos")]
#[test]
fn queue_commands_migrate_legacy_macos_store_on_next_write() {
    let temp_dir = tempfile::tempdir().unwrap();
    let home_dir = temp_dir.path().join("home");
    let downloads_dir = temp_dir.path().join("downloads");
    let native_store = home_dir
        .join("Library")
        .join("Application Support")
        .join("FluxDown")
        .join("queue.json");
    let legacy_store = home_dir
        .join(".local")
        .join("share")
        .join("fluxdown")
        .join("queue.json");

    let legacy_add = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            legacy_store.to_str().unwrap(),
            "add",
            "http://127.0.0.1:9/legacy.bin",
            "--output",
            downloads_dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        legacy_add.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&legacy_add.stderr)
    );
    assert!(legacy_store.exists(), "missing {}", legacy_store.display());
    assert!(!native_store.exists());

    let legacy_list = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .env("HOME", &home_dir)
        .env_remove("XDG_DATA_HOME")
        .args(["list"])
        .output()
        .unwrap();
    assert!(
        legacy_list.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&legacy_list.stderr)
    );
    let legacy_tasks: Value = serde_json::from_slice(&legacy_list.stdout).unwrap();
    assert_eq!(legacy_tasks.as_array().unwrap().len(), 1);
    assert_eq!(legacy_tasks[0]["source"], "http://127.0.0.1:9/legacy.bin");

    let native_add = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .env("HOME", &home_dir)
        .env_remove("XDG_DATA_HOME")
        .args([
            "add",
            "http://127.0.0.1:9/native.bin",
            "--output",
            downloads_dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        native_add.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&native_add.stderr)
    );

    // 作者: long
    // 旧版 macOS 队列不能在升级后丢失；下一次默认写入必须把旧任务带到 Application Support 队列里。
    assert!(native_store.exists(), "missing {}", native_store.display());
    let migrated_list = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .env("HOME", &home_dir)
        .env_remove("XDG_DATA_HOME")
        .args(["list"])
        .output()
        .unwrap();
    assert!(
        migrated_list.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&migrated_list.stderr)
    );
    let migrated_tasks: Value = serde_json::from_slice(&migrated_list.stdout).unwrap();
    let sources = migrated_tasks
        .as_array()
        .unwrap()
        .iter()
        .map(|task| task["source"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(sources.len(), 2);
    assert!(sources.contains(&"http://127.0.0.1:9/legacy.bin"));
    assert!(sources.contains(&"http://127.0.0.1:9/native.bin"));
}

#[tokio::test]
async fn queue_resume_recovers_stale_running_task_before_transition() {
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let store = TaskStore::new(&store_path);
    let task = store
        .enqueue(DownloadRequest::new(
            "http://127.0.0.1:9/stale-resume.bin",
            temp_dir.path(),
        ))
        .await
        .unwrap();
    let mut running_task = task;
    running_task.set_state(DownloadState::Running);
    running_task.set_progress_with_speed(256, Some(1024), 128);
    running_task.updated_at_ms = 0;
    store.update(running_task.clone()).await.unwrap();

    let resume_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "resume",
            &running_task.id,
        ])
        .output()
        .unwrap();
    assert!(
        resume_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&resume_output.stderr)
    );
    let resumed: Value = serde_json::from_slice(&resume_output.stdout).unwrap();

    // 作者: long
    // 终端恢复命令要能直接处理上次异常退出留下的 running，避免用户必须先 list 一次才可继续。
    assert_eq!(resumed["state"], "queued");
    assert_eq!(resumed["downloaded_bytes"], 256);
    assert_eq!(resumed["error"], Value::Null);
    assert_eq!(list_task(&store_path, &running_task.id)["state"], "queued");
}

#[tokio::test]
async fn queue_pause_recovers_stale_running_task_before_transition() {
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let store = TaskStore::new(&store_path);
    let task = store
        .enqueue(DownloadRequest::new(
            "http://127.0.0.1:9/stale-pause.bin",
            temp_dir.path(),
        ))
        .await
        .unwrap();
    let mut running_task = task;
    running_task.set_state(DownloadState::Running);
    running_task.set_progress_with_speed(384, Some(1024), 192);
    running_task.updated_at_ms = 0;
    store.update(running_task.clone()).await.unwrap();

    let pause_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "pause",
            &running_task.id,
        ])
        .output()
        .unwrap();
    assert!(
        pause_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&pause_output.stderr)
    );
    let paused: Value = serde_json::from_slice(&pause_output.stdout).unwrap();

    // 作者: long
    // 暂停命令也要能接管异常退出留下的 running，让用户看到真实可恢复的暂停态和中断原因。
    assert_eq!(paused["state"], "paused");
    assert_eq!(paused["downloaded_bytes"], 384);
    assert_eq!(paused["error"], "任务中断，已暂停，可继续下载");
    assert_eq!(list_task(&store_path, &running_task.id)["state"], "paused");
}

#[tokio::test]
async fn queue_remove_recovers_stale_running_task_before_removal() {
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let store = TaskStore::new(&store_path);
    let task = store
        .enqueue(DownloadRequest::new(
            "http://127.0.0.1:9/stale-remove.bin",
            temp_dir.path(),
        ))
        .await
        .unwrap();
    let mut running_task = task;
    running_task.set_state(DownloadState::Running);
    running_task.set_progress_with_speed(640, Some(2048), 320);
    running_task.updated_at_ms = 0;
    store.update(running_task.clone()).await.unwrap();

    let remove_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "remove",
            &running_task.id,
        ])
        .output()
        .unwrap();
    assert!(
        remove_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&remove_output.stderr)
    );
    let removed: Value = serde_json::from_slice(&remove_output.stdout).unwrap();

    // 作者: long
    // 删除陈旧 running 任务也应先标记中断，方便脚本调用方知道删除的是崩溃残留任务。
    assert_eq!(removed["state"], "paused");
    assert_eq!(removed["downloaded_bytes"], 640);
    assert_eq!(removed["error"], "任务中断，已暂停，可继续下载");
    assert!(list_tasks(&store_path).as_array().unwrap().is_empty());
}

fn wait_for_running_progress(store_path: &std::path::Path, task_id: &str) -> Value {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let task = list_task(store_path, task_id);
        if task["state"] == "running" && task["downloaded_bytes"].as_u64().unwrap_or(0) > 0 {
            return task;
        }
        if Instant::now() >= deadline {
            panic!("timed out waiting for task {task_id} running progress; last task: {task}");
        }
        thread::sleep(Duration::from_millis(50));
    }
}

fn requested_range(request: &str) -> Option<(usize, usize)> {
    let range = request.lines().find_map(|line| {
        let (name, value) = line.split_once(':')?;
        if name.eq_ignore_ascii_case("range") {
            Some(value.trim())
        } else {
            None
        }
    })?;
    let value = range.strip_prefix("bytes=")?;
    let (start, end) = value.split_once('-')?;
    Some((start.parse().ok()?, end.parse().ok()?))
}

fn read_http_request(stream: &mut TcpStream) -> std::io::Result<String> {
    let mut buffer = Vec::with_capacity(2048);
    let mut chunk = [0; 512];
    loop {
        let read = stream.read(&mut chunk)?;
        if read == 0 {
            break;
        }
        buffer.extend_from_slice(&chunk[..read]);
        if buffer.windows(4).any(|window| window == b"\r\n\r\n") {
            break;
        }
    }
    Ok(String::from_utf8_lossy(&buffer).into_owned())
}

fn spawn_hls_http_server() -> (String, Vec<u8>, thread::JoinHandle<()>) {
    let first_segment = b"cli hls first segment".to_vec();
    let second_segment = b"cli hls second segment".to_vec();
    let expected = [first_segment.clone(), second_segment.clone()].concat();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        for _ in 0..3 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buffer = [0; 1024];
            let read = stream.read(&mut buffer).unwrap();
            let request = String::from_utf8_lossy(&buffer[..read]);
            let path = request
                .lines()
                .next()
                .and_then(|line| line.split_whitespace().nth(1))
                .unwrap_or("/");
            let (status, content_type, body): (&str, &str, Vec<u8>) = match path {
                "/playlist.m3u8" => (
                    "200 OK",
                    "application/vnd.apple.mpegurl",
                    b"#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:1,\nseg-1.ts\n#EXTINF:1,\nseg-2.ts\n#EXT-X-ENDLIST\n"
                        .to_vec(),
                ),
                "/seg-1.ts" => ("200 OK", "video/mp2t", first_segment.clone()),
                "/seg-2.ts" => ("200 OK", "video/mp2t", second_segment.clone()),
                _ => ("404 Not Found", "text/plain", b"not found".to_vec()),
            };
            let response = format!(
                "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            stream.write_all(response.as_bytes()).unwrap();
            stream.write_all(&body).unwrap();
        }
    });
    (format!("http://{address}/playlist.m3u8"), expected, server)
}

fn spawn_hls_master_http_server() -> (String, Vec<u8>, thread::JoinHandle<()>) {
    let expected = b"cli hls selected high variant".to_vec();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn({
        let expected = expected.clone();
        move || {
            for _ in 0..3 {
                let (mut stream, _) = listener.accept().unwrap();
                let mut buffer = [0; 1024];
                let read = stream.read(&mut buffer).unwrap();
                let request = String::from_utf8_lossy(&buffer[..read]);
                let path = request
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().nth(1))
                    .unwrap_or("/");
                let body = match path {
                    "/master.m3u8" => {
                        b"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nlow.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2\nhigh.m3u8\n".to_vec()
                    }
                    "/high.m3u8" => {
                        b"#EXTM3U\n#EXTINF:1,\nhigh.ts\n#EXT-X-ENDLIST\n".to_vec()
                    }
                    "/high.ts" => expected.clone(),
                    _ => Vec::new(),
                };
                let status = if path == "/master.m3u8" || path == "/high.m3u8" || path == "/high.ts"
                {
                    "200 OK"
                } else {
                    "404 Not Found"
                };
                let response = format!(
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                stream.write_all(response.as_bytes()).unwrap();
                stream.write_all(&body).unwrap();
            }
        }
    });
    (format!("http://{address}/master.m3u8"), expected, server)
}

fn spawn_checked_http_server(
    payload: &'static [u8],
    expected_path: &'static str,
) -> (String, thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buffer = [0; 1024];
        let read = stream.read(&mut buffer).unwrap();
        let request = String::from_utf8_lossy(&buffer[..read]);
        assert!(request.starts_with(&format!("GET {expected_path} ")));
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            payload.len()
        );
        stream.write_all(response.as_bytes()).unwrap();
        stream.write_all(payload).unwrap();
    });
    (address.to_string(), server)
}

#[test]
fn detect_and_support_commands_cover_webdav() {
    let detect_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "detect",
            "webdavs://cloud.example.com/remote.php/dav/files/archive.zip",
        ])
        .output()
        .unwrap();
    assert!(
        detect_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&detect_output.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&detect_output.stdout).trim(),
        "webdavs"
    );

    let support_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "support",
            "webdav://cloud.example.com/remote.php/dav/files/archive.zip",
        ])
        .output()
        .unwrap();
    assert!(
        support_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&support_output.stderr)
    );
    let support: Value = serde_json::from_slice(&support_output.stdout).unwrap();
    assert_eq!(support["protocol"], "webdav");
    assert_eq!(support["backend"], "built-in");
    assert_eq!(support["executable"], true);
}

#[test]
fn detect_command_outputs_stable_protocol_names() {
    let cases = [
        ("http://example.com/a.bin", "http"),
        ("https://example.com/a.bin", "https"),
        (
            "webdav://cloud.example.com/remote.php/dav/files/a.zip",
            "webdav",
        ),
        (
            "webdavs://cloud.example.com/remote.php/dav/files/a.zip",
            "webdavs",
        ),
        ("ftp://example.com/file.iso", "ftp"),
        ("ftps://example.com/file.iso", "ftps"),
        ("sftp://example.com/file.iso", "sftp"),
        ("smb://nas/share/file.iso", "smb"),
        ("custom://example.invalid/readme.txt", "unknown"),
        ("magnet:?xt=urn:btih:abc", "magnet"),
        ("ed2k://|file|x|1|hash|/", "ed2k"),
        ("https://example.com/file.torrent?token=abc", "torrent"),
        ("https://example.com/video.m3u8?token=abc", "m3u8"),
        ("/tmp/local.TORRENT", "torrent"),
        ("not-a-download-source", "unknown"),
    ];

    for (source, expected) in cases {
        let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
            .args(["detect", source])
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "source: {source}; stderr: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(
            String::from_utf8_lossy(&output.stdout).trim(),
            expected,
            "{source}"
        );
    }
}

#[test]
fn download_command_uses_threads_for_http_ranges() {
    let payload = Arc::new(
        (0..(256 * 1024))
            .map(|index| (index % 251) as u8)
            .collect::<Vec<_>>(),
    );
    let range_hits = Arc::new(AtomicUsize::new(0));
    let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let address = listener.local_addr().unwrap();
    let server_payload = Arc::clone(&payload);
    let server_range_hits = Arc::clone(&range_hits);
    let server_done = Arc::clone(&done);
    let server = thread::spawn(move || {
        let mut handlers = Vec::new();
        while !server_done.load(Ordering::SeqCst) {
            let Ok((mut stream, _)) = listener.accept() else {
                thread::sleep(Duration::from_millis(10));
                continue;
            };
            // 作者: long
            // listener 为了轮询退出使用非阻塞模式；已接受连接要切回阻塞写入，避免 Range body 偶发只写入一部分。
            stream
                .set_nonblocking(false)
                .expect("accepted range fixture stream should use blocking writes");
            let handler_payload = Arc::clone(&server_payload);
            let handler_range_hits = Arc::clone(&server_range_hits);
            // 作者: long
            // 多线程下载会同时打开多个 Range 连接，fixture 也要并发响应，才能稳定验证真实客户端行为。
            handlers.push(thread::spawn(move || {
                let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
                let request = match read_http_request(&mut stream) {
                    Ok(request) if request.is_empty() => return,
                    Ok(request) => request,
                    Err(error) if error.kind() == ErrorKind::WouldBlock => return,
                    Err(error) if error.kind() == ErrorKind::TimedOut => return,
                    Err(error) => panic!("test fixture failed to read request: {error}"),
                };
                let method = request
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().next())
                    .unwrap_or("GET");
                if method == "HEAD" {
                    let response = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nETag: \"fixture-v1\"\r\nConnection: close\r\n\r\n",
                        handler_payload.len()
                    );
                    let _ = stream.write_all(response.as_bytes());
                    let _ = stream.flush();
                    let _ = stream.shutdown(Shutdown::Write);
                    return;
                }

                let (status, extra_header, body) =
                    if let Some((start, end)) = requested_range(&request) {
                        handler_range_hits.fetch_add(1, Ordering::SeqCst);
                        (
                            "206 Partial Content",
                            format!(
                                "Content-Range: bytes {start}-{end}/{}\r\nAccept-Ranges: bytes\r\n",
                                handler_payload.len()
                            ),
                            handler_payload[start..=end].to_vec(),
                        )
                    } else {
                        (
                            "200 OK",
                            "Accept-Ranges: bytes\r\n".to_string(),
                            handler_payload.to_vec(),
                        )
                    };
                let response = format!(
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\n{extra_header}ETag: \"fixture-v1\"\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = stream.write_all(response.as_bytes());
                let _ = stream.write_all(&body);
                let _ = stream.flush();
                let _ = stream.shutdown(Shutdown::Write);
            }));
        }
        for handler in handlers {
            handler.join().unwrap();
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "download",
            &format!("http://{address}/payload.bin"),
            "--output",
            temp_dir.path().to_str().unwrap(),
            "--name",
            "payload.bin",
            "--threads",
            "4",
        ])
        .output()
        .unwrap();

    done.store(true, Ordering::SeqCst);
    server.join().unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        std::fs::read(temp_dir.path().join("payload.bin")).unwrap(),
        payload.as_slice()
    );

    let summary: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(summary["bytes_written"], payload.len() as u64);
    assert!(
        range_hits.load(Ordering::SeqCst) >= 2,
        "CLI --threads should trigger HTTP Range requests"
    );
}

#[test]
fn download_command_fetches_http_file() {
    let payload = b"fluxdown-cli-direct-download";
    let expected_sha256 = "671e23b189bb7a2041eff1b29f077b4e59460d30db56248fdcccafa012babfc8";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buffer = [0; 1024];
        let _ = stream.read(&mut buffer).unwrap();
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            payload.len()
        );
        stream.write_all(response.as_bytes()).unwrap();
        stream.write_all(payload).unwrap();
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "download",
            &format!("http://{address}/file.bin"),
            "--output",
            temp_dir.path().to_str().unwrap(),
            "--name",
            "payload.bin",
            "--sha256",
            expected_sha256,
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        std::fs::read(temp_dir.path().join("payload.bin")).unwrap(),
        payload
    );

    let summary: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(summary["protocol"], "http");
    assert_eq!(summary["backend"], "built-in");
    assert_eq!(summary["bytes_written"], payload.len() as u64);
    assert_eq!(summary["sha256"], expected_sha256);
    assert_eq!(
        summary["output_path"].as_str().unwrap(),
        temp_dir.path().join("payload.bin").to_string_lossy()
    );
}

#[test]
fn download_command_fails_when_sha256_mismatches() {
    let payload = b"fluxdown-cli-direct-download";
    let wrong_sha256 = "8810ad581e59f2bc3928b261707a71308f7e139eb04820366dc4d5c18d980225";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buffer = [0; 1024];
        let _ = stream.read(&mut buffer).unwrap();
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            payload.len()
        );
        stream.write_all(response.as_bytes()).unwrap();
        stream.write_all(payload).unwrap();
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "download",
            &format!("http://{address}/file.bin"),
            "--output",
            temp_dir.path().to_str().unwrap(),
            "--name",
            "payload.bin",
            "--sha256",
            wrong_sha256,
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(!output.status.success());
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains("SHA-256 mismatch"), "{stderr}");
    assert!(stderr.contains(wrong_sha256), "{stderr}");
}

#[test]
fn download_command_rejects_invalid_sha256_before_restart_cleanup() {
    let temp_dir = tempfile::tempdir().unwrap();
    let output_path = temp_dir.path().join("payload.bin");
    std::fs::write(&output_path, b"keep-existing-output").unwrap();

    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "download",
            "http://127.0.0.1:9/payload.bin",
            "--output",
            temp_dir.path().to_str().unwrap(),
            "--name",
            "payload.bin",
            "--sha256",
            "not-a-sha256",
            "--restart",
        ])
        .output()
        .unwrap();

    assert!(!output.status.success());
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains("invalid SHA-256 checksum"), "{stderr}");
    assert_eq!(
        std::fs::read(&output_path).unwrap(),
        b"keep-existing-output"
    );
}

#[test]
fn download_command_sanitizes_requested_output_name() {
    let payload = b"fluxdown-cli-safe-name";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buffer = [0; 1024];
        let _ = stream.read(&mut buffer).unwrap();
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            payload.len()
        );
        stream.write_all(response.as_bytes()).unwrap();
        stream.write_all(payload).unwrap();
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let output_dir = temp_dir.path().join("downloads");
    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "download",
            &format!("http://{address}/file.bin"),
            "--output",
            output_dir.to_str().unwrap(),
            "--name",
            "../outside:name?.bin",
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );

    let safe_path = output_dir.join("_outside_name_.bin");
    assert_eq!(std::fs::read(&safe_path).unwrap(), payload);
    assert!(!temp_dir.path().join("outside:name?.bin").exists());

    let summary: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        summary["output_path"].as_str().unwrap(),
        safe_path.to_string_lossy()
    );
}

#[test]
fn download_command_uses_host_name_for_root_url_when_name_is_omitted() {
    let payload = b"fluxdown-cli-root-name";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buffer = [0; 1024];
        let _ = stream.read(&mut buffer).unwrap();
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            payload.len()
        );
        stream.write_all(response.as_bytes()).unwrap();
        stream.write_all(payload).unwrap();
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let output_dir = temp_dir.path().join("downloads");
    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "download",
            &format!("http://{address}/"),
            "--output",
            output_dir.to_str().unwrap(),
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );

    let expected_path = output_dir.join("127.0.0.1");
    assert_eq!(std::fs::read(&expected_path).unwrap(), payload);
    let summary: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(summary["display_name"], "127.0.0.1");
    assert_eq!(
        summary["output_path"].as_str().unwrap(),
        expected_path.to_string_lossy()
    );
}

#[test]
fn add_command_stores_suggested_file_name_when_name_is_omitted() {
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let output_dir = temp_dir.path().join("downloads");
    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            "http://example.com/",
            "--output",
            output_dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();

    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );

    let task: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(task["file_name"], "example.com");
    let stored = list_task(&store_path, task["id"].as_str().unwrap());
    assert_eq!(stored["file_name"], "example.com");
}

#[test]
fn download_command_fetches_hls_playlist() {
    let (source, expected_payload, server) = spawn_hls_http_server();
    let temp_dir = tempfile::tempdir().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "download",
            &source,
            "--output",
            temp_dir.path().to_str().unwrap(),
            "--name",
            "cli-hls.m3u8",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    // 作者: long
    // CLI 的 HLS 下载必须返回一个可被脚本读取的最终产物；测试片段不是合法媒体流，因此稳定验证 fallback 的 TS 文件。
    assert_eq!(
        std::fs::read(temp_dir.path().join("cli-hls.ts")).unwrap(),
        expected_payload
    );

    let summary: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(summary["protocol"], "m3u8");
    assert_eq!(summary["backend"], "built-in");
    assert_eq!(summary["bytes_written"], expected_payload.len() as u64);
    assert_eq!(summary["total_bytes"], expected_payload.len() as u64);
    assert_eq!(summary["segments_written"], 2);
    assert_eq!(summary["display_name"], "cli-hls.ts");
    assert_eq!(
        summary["output_path"].as_str().unwrap(),
        temp_dir.path().join("cli-hls.ts").to_string_lossy()
    );
}

#[test]
fn download_command_applies_hls_variant_and_keep_ts_options() {
    let (source, expected_payload, server) = spawn_hls_master_http_server();
    let temp_dir = tempfile::tempdir().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "download",
            &source,
            "--output",
            temp_dir.path().to_str().unwrap(),
            "--name",
            "selected.m3u8",
            "--hls-variant-index",
            "1",
            "--hls-keep-ts",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    // 作者: long
    // CLI 选项必须真正影响 master playlist 的分支和最终扩展名，不能只停留在 clap 帮助文本。
    let output_path = temp_dir.path().join("selected.ts");
    assert_eq!(std::fs::read(&output_path).unwrap(), expected_payload);
    let summary: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(summary["display_name"], "selected.ts");
    assert_eq!(summary["segments_written"], 1);
}

#[test]
fn queue_commands_add_and_run_hls_task() {
    let (source, expected_payload, server) = spawn_hls_http_server();
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            &source,
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "queue-hls.m3u8",
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );
    let added: Value = serde_json::from_slice(&add_output.stdout).unwrap();
    let task_id = added["id"].as_str().unwrap().to_string();
    assert_eq!(added["protocol"], "m3u8");
    assert_eq!(added["state"], "queued");

    let run_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "run",
            "--concurrency",
            "1",
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        run_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&run_output.stderr)
    );
    assert_eq!(
        std::fs::read(downloads_dir.join("queue-hls.ts")).unwrap(),
        expected_payload
    );

    let report: Value = serde_json::from_slice(&run_output.stdout).unwrap();
    assert_eq!(report["total_queued"], 1);
    assert_eq!(report["finished"], 1);
    assert_eq!(report["failed"], 0);
    assert_eq!(report["tasks"][0]["id"], task_id);
    assert_eq!(report["tasks"][0]["state"], "finished");
    assert_eq!(report["tasks"][0]["file_name"], "queue-hls.ts");
    assert_eq!(
        report["tasks"][0]["downloaded_bytes"],
        expected_payload.len() as u64
    );

    let final_list = list_tasks(&store_path);
    // 作者: long
    // 队列页展示依赖持久化任务里的最终文件名，HLS 从 .m3u8 变成真实产物后必须同步写回。
    assert_eq!(final_list[0]["file_name"], "queue-hls.ts");
    assert_eq!(final_list[0]["state"], "finished");
}

#[test]
fn queue_start_runs_hls_task() {
    let (source, expected_payload, server) = spawn_hls_http_server();
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            &source,
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "start-hls.m3u8",
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );
    let added: Value = serde_json::from_slice(&add_output.stdout).unwrap();
    let task_id = added["id"].as_str().unwrap().to_string();
    assert_eq!(added["protocol"], "m3u8");

    let start_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "start", &task_id])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        start_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&start_output.stderr)
    );
    assert_eq!(
        std::fs::read(downloads_dir.join("start-hls.ts")).unwrap(),
        expected_payload
    );

    let report: Value = serde_json::from_slice(&start_output.stdout).unwrap();
    assert_eq!(report["task"]["id"], task_id);
    assert_eq!(report["task"]["state"], "finished");
    assert_eq!(report["task"]["file_name"], "start-hls.ts");
    assert_eq!(
        report["summary"]["segments_written"], 2,
        "CLI start should expose the HLS segment summary"
    );

    let final_list = list_tasks(&store_path);
    // 作者: long
    // CLI start 是单任务入口，HLS 完成后也要把 .m3u8 替换成最终产物名，保持脚本和队列页语义一致。
    assert_eq!(final_list[0]["file_name"], "start-hls.ts");
    assert_eq!(
        final_list[0]["downloaded_bytes"],
        expected_payload.len() as u64
    );
}

#[test]
fn download_command_restart_replaces_existing_http_file() {
    let payload = b"fluxdown-cli-direct-restarted-download";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buffer = [0; 2048];
        let read = stream.read(&mut buffer).unwrap();
        let request = String::from_utf8_lossy(&buffer[..read]);
        assert!(!request.to_ascii_lowercase().contains("range:"));
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            payload.len()
        );
        stream.write_all(response.as_bytes()).unwrap();
        stream.write_all(payload).unwrap();
    });

    let temp_dir = tempfile::tempdir().unwrap();
    std::fs::write(temp_dir.path().join("payload.bin"), b"stale complete file").unwrap();
    std::fs::write(
        temp_dir.path().join(".payload.bin.fluxdown-owner"),
        format!(
            "{:x}",
            Sha256::digest(format!("direct\nhttp://{address}/payload.bin"))
        ),
    )
    .unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "download",
            &format!("http://{address}/payload.bin"),
            "--output",
            temp_dir.path().to_str().unwrap(),
            "--name",
            "payload.bin",
            "--restart",
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        std::fs::read(temp_dir.path().join("payload.bin")).unwrap(),
        payload
    );

    let summary: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(summary["bytes_written"], payload.len() as u64);
    assert_eq!(summary["resumed_from"], 0);
}

#[test]
fn download_command_treats_416_as_already_complete() {
    let payload = b"fluxdown-cli-already-complete";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        for attempt in 0..2 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buffer = [0; 2048];
            let read = stream.read(&mut buffer).unwrap();
            let request = String::from_utf8_lossy(&buffer[..read]);
            assert_eq!(
                request.to_ascii_lowercase().contains("range:"),
                attempt == 1
            );
            let response = if attempt == 0 {
                format!(
                    "HTTP/1.1 200 OK\r\nETag: \"v1\"\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    payload.len(),
                    String::from_utf8_lossy(payload)
                )
            } else {
                assert!(request.to_ascii_lowercase().contains("if-range: \"v1\""));
                format!(
                    "HTTP/1.1 416 Range Not Satisfiable\r\nETag: \"v1\"\r\nContent-Range: bytes */{}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    payload.len()
                )
            };
            stream.write_all(response.as_bytes()).unwrap();
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let download = || {
        Command::new(env!("CARGO_BIN_EXE_fluxdown"))
            .args([
                "download",
                &format!("http://{address}/payload.bin"),
                "--output",
                temp_dir.path().to_str().unwrap(),
                "--name",
                "payload.bin",
                "--threads",
                "1",
            ])
            .output()
            .unwrap()
    };

    let first = download();
    assert!(
        first.status.success(),
        "{}",
        String::from_utf8_lossy(&first.stderr)
    );
    let output = download();

    server.join().unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        std::fs::read(temp_dir.path().join("payload.bin")).unwrap(),
        payload
    );

    let summary: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(summary["bytes_written"], payload.len() as u64);
    assert_eq!(summary["resumed_from"], payload.len() as u64);
    assert_eq!(summary["total_bytes"], payload.len() as u64);
}

#[test]
fn queue_commands_add_list_and_run_http_task() {
    let payload = b"fluxdown-cli-queued-download";
    let expected_sha256 = "dc5c62fa4e33d514df73305388ed24022ba3823d7529bc13a97a749bc9f505b3";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buffer = [0; 1024];
        let _ = stream.read(&mut buffer).unwrap();
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            payload.len()
        );
        stream.write_all(response.as_bytes()).unwrap();
        stream.write_all(payload).unwrap();
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");
    let source = format!("http://{address}/queued.bin");

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            &source,
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "queued.bin",
            "--sha256",
            expected_sha256,
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );
    let added: Value = serde_json::from_slice(&add_output.stdout).unwrap();
    let task_id = added["id"].as_str().unwrap().to_string();
    assert_eq!(added["state"], "queued");
    assert_eq!(added["source"], source);
    assert_eq!(added["expected_sha256"], expected_sha256);

    let list_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "list"])
        .output()
        .unwrap();
    assert!(
        list_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&list_output.stderr)
    );
    let listed: Value = serde_json::from_slice(&list_output.stdout).unwrap();
    assert_eq!(listed.as_array().unwrap().len(), 1);
    assert_eq!(listed[0]["id"], task_id);
    assert_eq!(listed[0]["state"], "queued");
    assert_eq!(listed[0]["expected_sha256"], expected_sha256);

    let pause_queued_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "pause", &task_id])
        .output()
        .unwrap();
    assert!(
        pause_queued_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&pause_queued_output.stderr)
    );
    let paused: Value = serde_json::from_slice(&pause_queued_output.stdout).unwrap();
    assert_eq!(paused["state"], "paused");

    let resume_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "resume", &task_id])
        .output()
        .unwrap();
    assert!(
        resume_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&resume_output.stderr)
    );
    let resumed: Value = serde_json::from_slice(&resume_output.stdout).unwrap();
    assert_eq!(resumed["state"], "queued");

    let run_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "run",
            "--concurrency",
            "1",
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        run_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&run_output.stderr)
    );
    assert_eq!(
        std::fs::read(downloads_dir.join("queued.bin")).unwrap(),
        payload
    );
    let report: Value = serde_json::from_slice(&run_output.stdout).unwrap();
    assert_eq!(report["total_queued"], 1);
    assert_eq!(report["started"], 1);
    assert_eq!(report["finished"], 1);
    assert_eq!(report["failed"], 0);
    assert_eq!(report["tasks"][0]["id"], task_id);
    assert_eq!(report["tasks"][0]["state"], "finished");
    assert_eq!(report["tasks"][0]["downloaded_bytes"], payload.len() as u64);
    assert_eq!(report["tasks"][0]["expected_sha256"], expected_sha256);

    let final_list_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "list"])
        .output()
        .unwrap();
    assert!(
        final_list_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&final_list_output.stderr)
    );
    let final_list: Value = serde_json::from_slice(&final_list_output.stdout).unwrap();
    assert_eq!(final_list[0]["id"], task_id);
    assert_eq!(final_list[0]["state"], "finished");
    assert_eq!(final_list[0]["expected_sha256"], expected_sha256);

    let pause_finished_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "pause", &task_id])
        .output()
        .unwrap();
    assert!(!pause_finished_output.status.success());

    let resume_finished_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "resume", &task_id])
        .output()
        .unwrap();
    assert!(!resume_finished_output.status.success());

    let after_invalid_transition_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "list"])
        .output()
        .unwrap();
    assert!(
        after_invalid_transition_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&after_invalid_transition_output.stderr)
    );
    let after_invalid_transition: Value =
        serde_json::from_slice(&after_invalid_transition_output.stdout).unwrap();
    assert_eq!(after_invalid_transition[0]["state"], "finished");
}

#[test]
fn queue_add_persists_torrent_file_indices() {
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            "/tmp/multi-file.torrent",
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "multi-file.torrent",
            "--torrent-file-index",
            "2",
            "--torrent-file-index",
            "0",
            "--torrent-file-index",
            "2",
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );
    let added: Value = serde_json::from_slice(&add_output.stdout).unwrap();
    let task_id = added["id"].as_str().unwrap().to_string();
    assert_eq!(added["protocol"], "torrent");
    assert_eq!(added["torrent_file_indices"], serde_json::json!([0, 2]));

    let listed = list_task(&store_path, &task_id);
    assert_eq!(listed["torrent_file_indices"], serde_json::json!([0, 2]));
}

#[test]
fn queue_add_rejects_invalid_sha256_without_writing_queue() {
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            "http://127.0.0.1:9/queued.bin",
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "queued.bin",
            "--sha256",
            "not-a-sha256",
        ])
        .output()
        .unwrap();

    assert!(!add_output.status.success());
    let stderr = String::from_utf8_lossy(&add_output.stderr);
    assert!(stderr.contains("invalid SHA-256 checksum"), "{stderr}");
    assert!(
        !store_path.exists(),
        "invalid add must not create a queue file"
    );
}

#[test]
fn queue_run_marks_task_failed_when_sha256_mismatches() {
    let payload = b"fluxdown-cli-queued-download";
    let wrong_sha256 = "8810ad581e59f2bc3928b261707a71308f7e139eb04820366dc4d5c18d980225";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buffer = [0; 1024];
        let _ = stream.read(&mut buffer).unwrap();
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            payload.len()
        );
        stream.write_all(response.as_bytes()).unwrap();
        stream.write_all(payload).unwrap();
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");
    let source = format!("http://{address}/queued.bin");

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            &source,
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "queued.bin",
            "--sha256",
            wrong_sha256,
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );

    let run_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "run",
            "--concurrency",
            "1",
            "--retry-attempts",
            "0",
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    let report: Value = serde_json::from_slice(&run_output.stdout).unwrap();
    assert_eq!(report["finished"], 0);
    assert_eq!(run_output.status.code(), Some(1));
    assert_eq!(report["failed"], 1);
    assert_eq!(report["tasks"][0]["state"], "failed");
    let error = report["tasks"][0]["error"].as_str().unwrap();
    assert!(error.contains("SHA-256 mismatch"), "{error}");
    assert!(error.contains(wrong_sha256), "{error}");
}

#[test]
fn queue_commands_redact_url_credentials_from_json_output() {
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");
    let source = "ftp://user:p%40ss@example.com/private/file.bin";

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            source,
            "--output",
            downloads_dir.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );
    let add_stdout = String::from_utf8_lossy(&add_output.stdout);
    let added: Value = serde_json::from_str(&add_stdout).unwrap();
    assert_eq!(
        added["source"],
        "ftp://***:***@example.com/private/file.bin"
    );
    assert!(!add_stdout.contains("user"));
    assert!(!add_stdout.contains("p%40ss"));

    let list_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "list"])
        .output()
        .unwrap();
    assert!(
        list_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&list_output.stderr)
    );
    let list_stdout = String::from_utf8_lossy(&list_output.stdout);
    let listed: Value = serde_json::from_str(&list_stdout).unwrap();
    assert_eq!(
        listed[0]["source"],
        "ftp://***:***@example.com/private/file.bin"
    );
    assert!(!list_stdout.contains("user"));
    assert!(!list_stdout.contains("p%40ss"));

    let raw_store = std::fs::read_to_string(&store_path).unwrap();
    assert!(raw_store.contains(source));
}

#[test]
fn failed_start_keeps_json_and_returns_failure_exit_code() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut request = [0; 2048];
        let _ = stream.read(&mut request).unwrap();
        stream
            .write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            .unwrap();
    });
    let root = tempfile::tempdir().unwrap();
    let store = root.path().join("queue.json");
    let added = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store.to_str().unwrap(),
            "add",
            &format!("http://{address}/missing"),
            "--output",
            root.path().to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(added.status.success());
    let task: Value = serde_json::from_slice(&added.stdout).unwrap();
    let result = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store.to_str().unwrap(),
            "start",
            task["id"].as_str().unwrap(),
            "--retry-attempts",
            "0",
        ])
        .output()
        .unwrap();
    server.join().unwrap();
    assert_eq!(result.status.code(), Some(1));
    let report: Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(report["task"]["state"], "failed");
    assert!(report["task"]["error"].as_str().is_some());
}

#[test]
fn queue_add_persists_only_credential_reference_in_display_output() {
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            "https://example.com/private.bin",
            "--output",
            downloads_dir.to_str().unwrap(),
            "--credential-ref",
            " office-http ",
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );

    let stdout = String::from_utf8_lossy(&add_output.stdout);
    let task: Value = serde_json::from_str(&stdout).unwrap();
    assert_eq!(task["credential_ref"], "office-http");
    assert!(!stdout.contains("password"));
    assert!(!stdout.contains("username"));

    let raw_store = std::fs::read_to_string(&store_path).unwrap();
    assert!(raw_store.contains("office-http"));
    assert!(!raw_store.contains("password"));
}

#[test]
fn queue_commands_redact_magnet_tracker_credentials_from_json_output() {
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");
    let source =
        "magnet:?xt=urn:btih:abc&tr=https%3A%2F%2Fuser%3Ap%2540ss%40tracker.example.com%2Fannounce";

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            source,
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "magnet-download",
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );
    let add_stdout = String::from_utf8_lossy(&add_output.stdout);
    let added: Value = serde_json::from_str(&add_stdout).unwrap();
    assert!(added["source"].as_str().unwrap().contains("***"));
    assert!(!add_stdout.contains("user"));
    assert!(!add_stdout.contains("p%2540ss"));

    let list_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "list"])
        .output()
        .unwrap();
    assert!(
        list_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&list_output.stderr)
    );
    let list_stdout = String::from_utf8_lossy(&list_output.stdout);
    let listed: Value = serde_json::from_str(&list_stdout).unwrap();
    assert!(listed[0]["source"].as_str().unwrap().contains("***"));
    assert!(!list_stdout.contains("user"));
    assert!(!list_stdout.contains("p%2540ss"));

    let raw_store = std::fs::read_to_string(&store_path).unwrap();
    assert!(raw_store.contains(source));
}

#[test]
fn queue_run_defaults_to_five_concurrent_tasks() {
    let payload = vec![b's'; 128 * 1024];
    let active = Arc::new(AtomicUsize::new(0));
    let max_active = Arc::new(AtomicUsize::new(0));
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server_active = Arc::clone(&active);
    let server_max_active = Arc::clone(&max_active);
    let server = thread::spawn(move || {
        let mut workers = Vec::new();
        for _ in 0..5 {
            let (mut stream, _) = listener.accept().unwrap();
            let active = Arc::clone(&server_active);
            let max_active = Arc::clone(&server_max_active);
            let payload = payload.clone();
            workers.push(thread::spawn(move || {
                let current = active.fetch_add(1, Ordering::SeqCst) + 1;
                max_active.fetch_max(current, Ordering::SeqCst);
                let mut buffer = [0; 2048];
                let _ = stream.read(&mut buffer).unwrap();
                // 作者: long。等待全部并发连接到齐再发送，避免依赖短暂重叠窗口而受 CI 调度影响；
                // 超时后仍响应让队列退出，最终峰值断言继续识别真实并发不足。
                let deadline = Instant::now() + Duration::from_secs(5);
                while max_active.load(Ordering::SeqCst) < 5 && Instant::now() < deadline {
                    thread::sleep(Duration::from_millis(5));
                }
                let response = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    payload.len()
                );
                stream.write_all(response.as_bytes()).unwrap();
                stream.write_all(&payload).unwrap();
                stream.flush().unwrap();
                active.fetch_sub(1, Ordering::SeqCst);
            }));
        }
        for worker in workers {
            worker.join().unwrap();
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");
    for index in 0..5 {
        let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
            .args([
                "--store",
                store_path.to_str().unwrap(),
                "add",
                &format!("http://{address}/default-{index}.bin"),
                "--output",
                downloads_dir.to_str().unwrap(),
                "--name",
                &format!("default-{index}.bin"),
            ])
            .output()
            .unwrap();
        assert!(
            add_output.status.success(),
            "stderr: {}",
            String::from_utf8_lossy(&add_output.stderr)
        );
    }

    let run_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "run",
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        run_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&run_output.stderr)
    );
    let report: Value = serde_json::from_slice(&run_output.stdout).unwrap();
    assert_eq!(report["total_queued"], 5);
    assert_eq!(report["started"], 5);
    assert_eq!(report["finished"], 5);
    assert_eq!(max_active.load(Ordering::SeqCst), 5);
}

#[test]
fn queue_run_can_remove_running_task_from_separate_cli_process() {
    let payload = vec![b'z'; 512 * 1024];
    let total_bytes = payload.len() as u64;
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buffer = [0; 2048];
        let _ = stream.read(&mut buffer).unwrap();
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            payload.len()
        );
        if stream.write_all(response.as_bytes()).is_err() {
            return;
        }
        for chunk in payload.chunks(16 * 1024) {
            if stream.write_all(chunk).is_err() {
                break;
            }
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");
    let source = format!("http://{address}/delete-running.bin");
    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            &source,
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "delete-running.bin",
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );
    let added: Value = serde_json::from_slice(&add_output.stdout).unwrap();
    let task_id = added["id"].as_str().unwrap().to_string();

    let run_child = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "run",
            "--concurrency",
            "1",
            "--threads",
            "1",
            "--speed-limit-mbps",
            "0.05",
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();

    let running = wait_for_running_progress(&store_path, &task_id);
    assert!(running["downloaded_bytes"].as_u64().unwrap() < total_bytes);

    let remove_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "remove", &task_id])
        .output()
        .unwrap();
    assert!(
        remove_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&remove_output.stderr)
    );
    let removed: Value = serde_json::from_slice(&remove_output.stdout).unwrap();
    assert_eq!(removed["id"], task_id);
    assert_eq!(removed["state"], "running");

    let run_output = wait_for_cli_output(run_child, Duration::from_secs(20));
    server.join().unwrap();
    assert!(
        run_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&run_output.stderr)
    );
    let report: Value = serde_json::from_slice(&run_output.stdout).unwrap();
    assert_eq!(report["started"], 1);
    assert_eq!(report["finished"], 0);
    assert_eq!(report["failed"], 0);
    assert_eq!(report["tasks"][0]["id"], task_id);
    assert_eq!(report["tasks"][0]["state"], "paused");

    let final_tasks = list_tasks(&store_path);
    assert!(
        final_tasks.as_array().unwrap().is_empty(),
        "removed running task should not be restored to the queue: {final_tasks}"
    );
}

#[test]
fn queue_run_can_pause_and_resume_running_task_from_separate_cli_process() {
    let payload = vec![b'x'; 512 * 1024];
    let total_bytes = payload.len() as u64;
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        for _ in 0..2 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buffer = [0; 2048];
            let read = stream.read(&mut buffer).unwrap();
            let request = String::from_utf8_lossy(&buffer[..read]);
            let start = request
                .lines()
                .find_map(|line| {
                    let line = line.trim();
                    line.strip_prefix("Range: bytes=")
                        .or_else(|| line.strip_prefix("range: bytes="))
                })
                .and_then(|range| range.split('-').next())
                .and_then(|start| start.parse::<usize>().ok())
                .unwrap_or(0);
            let status = if start == 0 {
                "HTTP/1.1 200 OK".to_string()
            } else {
                format!(
                    "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {}-{}/{}",
                    start,
                    payload.len() - 1,
                    payload.len()
                )
            };
            let response = format!(
                "{status}\r\nAccept-Ranges: bytes\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                payload.len() - start
            );
            if stream.write_all(response.as_bytes()).is_err() {
                continue;
            }
            for chunk in payload[start..].chunks(16 * 1024) {
                if stream.write_all(chunk).is_err() {
                    break;
                }
            }
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");
    let source = format!("http://{address}/slow.bin");
    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            &source,
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "slow.bin",
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );
    let added: Value = serde_json::from_slice(&add_output.stdout).unwrap();
    let task_id = added["id"].as_str().unwrap().to_string();

    let run_child = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "run",
            "--concurrency",
            "1",
            "--threads",
            "1",
            "--speed-limit-mbps",
            "0.05",
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();

    let running = wait_for_running_progress(&store_path, &task_id);
    assert!(running["downloaded_bytes"].as_u64().unwrap() < total_bytes);

    let pause_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "pause", &task_id])
        .output()
        .unwrap();
    assert!(
        pause_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&pause_output.stderr)
    );
    let paused_by_command: Value = serde_json::from_slice(&pause_output.stdout).unwrap();
    assert_eq!(paused_by_command["state"], "paused");

    let run_output = wait_for_cli_output(run_child, Duration::from_secs(20));
    assert!(
        run_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&run_output.stderr)
    );
    let report: Value = serde_json::from_slice(&run_output.stdout).unwrap();
    assert_eq!(report["started"], 1);
    assert_eq!(report["finished"], 0);
    assert_eq!(report["failed"], 0);
    assert_eq!(report["tasks"][0]["state"], "paused");

    let final_task = list_task(&store_path, &task_id);
    assert_eq!(final_task["state"], "paused");
    let downloaded = final_task["downloaded_bytes"].as_u64().unwrap();
    assert!(downloaded > 0, "paused task should keep partial progress");
    assert!(
        downloaded < total_bytes,
        "paused task should not finish before pause"
    );
    let partial_size = std::fs::metadata(downloads_dir.join("slow.bin"))
        .unwrap()
        .len();
    assert_eq!(partial_size, downloaded);

    let resume_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args(["--store", store_path.to_str().unwrap(), "resume", &task_id])
        .output()
        .unwrap();
    assert!(
        resume_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&resume_output.stderr)
    );
    let resumed: Value = serde_json::from_slice(&resume_output.stdout).unwrap();
    assert_eq!(resumed["state"], "queued");

    let rerun_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "run",
            "--concurrency",
            "1",
            "--threads",
            "1",
        ])
        .output()
        .unwrap();
    server.join().unwrap();
    assert!(
        rerun_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&rerun_output.stderr)
    );
    let rerun_report: Value = serde_json::from_slice(&rerun_output.stdout).unwrap();
    assert_eq!(rerun_report["started"], 1);
    assert_eq!(rerun_report["finished"], 1);
    assert_eq!(rerun_report["failed"], 0);
    assert_eq!(rerun_report["tasks"][0]["state"], "finished");

    let finished_task = list_task(&store_path, &task_id);
    assert_eq!(finished_task["state"], "finished");
    assert_eq!(finished_task["downloaded_bytes"], total_bytes);
    assert_eq!(
        std::fs::read(downloads_dir.join("slow.bin")).unwrap(),
        vec![b'x'; total_bytes as usize]
    );
}

#[test]
fn queue_run_retries_failed_http_task() {
    let payload = b"fluxdown-cli-retried-download";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let attempts = Arc::new(AtomicUsize::new(0));
    let server_attempts = Arc::clone(&attempts);
    let server = thread::spawn(move || {
        for _ in 0..2 {
            let (mut stream, _) = listener.accept().unwrap();
            let attempt = server_attempts.fetch_add(1, Ordering::SeqCst) + 1;
            let mut buffer = [0; 1024];
            let _ = stream.read(&mut buffer).unwrap();
            if attempt == 1 {
                let response = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                stream.write_all(response.as_bytes()).unwrap();
            } else {
                let response = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    payload.len()
                );
                stream.write_all(response.as_bytes()).unwrap();
                stream.write_all(payload).unwrap();
            }
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");
    let source = format!("http://{address}/retry.bin");

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            &source,
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "retry.bin",
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );

    let run_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "run",
            "--concurrency",
            "1",
            "--retry-attempts",
            "1",
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        run_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&run_output.stderr)
    );
    assert_eq!(attempts.load(Ordering::SeqCst), 2);
    assert_eq!(
        std::fs::read(downloads_dir.join("retry.bin")).unwrap(),
        payload
    );
    let report: Value = serde_json::from_slice(&run_output.stdout).unwrap();
    assert_eq!(report["finished"], 1);
    assert_eq!(report["failed"], 0);
    assert_eq!(report["tasks"][0]["state"], "finished");
}

#[test]
fn queue_run_retries_three_times_by_default() {
    let payload = b"fluxdown-cli-default-retry";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let attempts = Arc::new(AtomicUsize::new(0));
    let server_attempts = Arc::clone(&attempts);
    let server = thread::spawn(move || {
        for _ in 0..4 {
            let (mut stream, _) = listener.accept().unwrap();
            let attempt = server_attempts.fetch_add(1, Ordering::SeqCst) + 1;
            let mut buffer = [0; 1024];
            let _ = stream.read(&mut buffer).unwrap();
            if attempt <= 3 {
                let response = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                stream.write_all(response.as_bytes()).unwrap();
            } else {
                let response = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    payload.len()
                );
                stream.write_all(response.as_bytes()).unwrap();
                stream.write_all(payload).unwrap();
            }
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");
    let source = format!("http://{address}/default-retry.bin");

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            &source,
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "default-retry.bin",
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );

    let run_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "run",
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        run_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&run_output.stderr)
    );
    assert_eq!(attempts.load(Ordering::SeqCst), 4);
    assert_eq!(
        std::fs::read(downloads_dir.join("default-retry.bin")).unwrap(),
        payload
    );
    let report: Value = serde_json::from_slice(&run_output.stdout).unwrap();
    assert_eq!(report["finished"], 1);
    assert_eq!(report["failed"], 0);
    assert_eq!(report["tasks"][0]["state"], "finished");
}

#[test]
fn queue_start_restart_replaces_existing_http_output() {
    let payload = b"fluxdown-cli-restarted-download";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buffer = [0; 2048];
        let read = stream.read(&mut buffer).unwrap();
        let request = String::from_utf8_lossy(&buffer[..read]);
        assert!(!request.to_ascii_lowercase().contains("range:"));
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            payload.len()
        );
        stream.write_all(response.as_bytes()).unwrap();
        stream.write_all(payload).unwrap();
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");
    std::fs::create_dir_all(&downloads_dir).unwrap();
    std::fs::write(downloads_dir.join("restart.bin"), b"stale complete file").unwrap();
    let source = format!("http://{address}/restart.bin");

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            &source,
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "restart.bin",
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );
    let added: Value = serde_json::from_slice(&add_output.stdout).unwrap();
    let task_id = added["id"].as_str().unwrap().to_string();

    std::fs::write(
        downloads_dir.join(".restart.bin.fluxdown-owner"),
        format!("{:x}", Sha256::digest(format!("{task_id}\n{source}"))),
    )
    .unwrap();

    let start_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "start",
            &task_id,
            "--restart",
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        start_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&start_output.stderr)
    );
    assert_eq!(
        std::fs::read(downloads_dir.join("restart.bin")).unwrap(),
        payload
    );
    let report: Value = serde_json::from_slice(&start_output.stdout).unwrap();
    assert_eq!(report["task"]["state"], "finished");
    assert_eq!(report["task"]["downloaded_bytes"], payload.len() as u64);
}

#[test]
fn download_command_fetches_webdav_file_through_http_transport() {
    let payload = b"fluxdown-cli-webdav-download";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buffer = [0; 1024];
        let _ = stream.read(&mut buffer).unwrap();
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            payload.len()
        );
        stream.write_all(response.as_bytes()).unwrap();
        stream.write_all(payload).unwrap();
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "download",
            &format!("webdav://{address}/remote.php/dav/files/payload.bin"),
            "--output",
            temp_dir.path().to_str().unwrap(),
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        std::fs::read(temp_dir.path().join("payload.bin")).unwrap(),
        payload
    );

    let summary: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(summary["protocol"], "webdav");
    assert_eq!(summary["backend"], "built-in");
    assert_eq!(summary["bytes_written"], payload.len() as u64);
}

#[test]
fn queue_commands_add_and_run_webdav_task() {
    let payload = b"fluxdown-cli-queued-webdav";
    let (address, server) =
        spawn_checked_http_server(payload, "/remote.php/dav/files/queue-webdav.bin");
    let temp_dir = tempfile::tempdir().unwrap();
    let store_path = temp_dir.path().join("queue.json");
    let downloads_dir = temp_dir.path().join("downloads");

    let add_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "add",
            &format!("webdav://{address}/remote.php/dav/files/queue-webdav.bin"),
            "--output",
            downloads_dir.to_str().unwrap(),
            "--name",
            "queue-webdav.txt",
        ])
        .output()
        .unwrap();
    assert!(
        add_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&add_output.stderr)
    );
    let added: Value = serde_json::from_slice(&add_output.stdout).unwrap();
    let task_id = added["id"].as_str().unwrap().to_string();
    assert_eq!(added["protocol"], "webdav");

    let run_output = Command::new(env!("CARGO_BIN_EXE_fluxdown"))
        .args([
            "--store",
            store_path.to_str().unwrap(),
            "run",
            "--concurrency",
            "1",
            "--threads",
            "1",
        ])
        .output()
        .unwrap();

    server.join().unwrap();
    assert!(
        run_output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&run_output.stderr)
    );
    assert_eq!(
        std::fs::read(downloads_dir.join("queue-webdav.txt")).unwrap(),
        payload
    );

    let report: Value = serde_json::from_slice(&run_output.stdout).unwrap();
    assert_eq!(report["finished"], 1);
    assert_eq!(report["failed"], 0);
    assert_eq!(report["tasks"][0]["id"], task_id);
    assert_eq!(report["tasks"][0]["state"], "finished");
    assert_eq!(report["tasks"][0]["file_name"], "queue-webdav.txt");

    let final_list = list_tasks(&store_path);
    // 作者: long
    // WebDAV 在队列里走 HTTP 传输映射，完成后仍要像普通任务一样保留用户指定的保存文件名。
    assert_eq!(final_list[0]["file_name"], "queue-webdav.txt");
    assert_eq!(final_list[0]["downloaded_bytes"], payload.len() as u64);
}
