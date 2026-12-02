use super::*;

pub const MAX_BACKUP_TASKS: usize = 10_000;
pub const MAX_BACKUP_BYTES: usize = 32 * 1024 * 1024;

#[derive(Serialize, Deserialize)]
pub struct QueueBackup {
    pub format: String,
    pub version: u32,
    pub tasks: Vec<DownloadTask>,
}

impl TaskStore {
    pub async fn task_storage(
        &self,
        id: &str,
        delete: bool,
        preview_token: Option<&str>,
    ) -> Result<serde_json::Value, TaskStoreError> {
        let _execution = self
            .try_lock_task(id)
            .await?
            .ok_or_else(|| std::io::Error::other("任务正在执行，请稍后重试"))?;
        let task = self.get(id).await?;
        let result = crate::downloader::task_storage(&task, delete, preview_token)
            .await
            .map_err(|error| std::io::Error::other(error.to_string()))?;
        if delete {
            self.remove_many(&[id.to_owned()]).await?;
        }
        Ok(result)
    }
    pub async fn export_backup(&self) -> Result<QueueBackup, TaskStoreError> {
        let tasks = self.list().await?;
        if tasks.iter().any(|task| task.output_dir.is_relative()) {
            return Err(std::io::Error::other(
                "旧任务保存路径未绑定；请先通过 CLI bind-paths 指定原工作目录再导出",
            )
            .into());
        }
        let backup = QueueBackup {
            format: "fluxdown-queue".into(),
            version: 1,
            tasks,
        };
        // 作者: long。不能生成导入端拒绝的备份；数量、结构和字节预算与恢复使用同一校验。
        validate_backup(&backup)?;
        Ok(backup)
    }
    pub async fn preview_backup(
        &self,
        backup: &QueueBackup,
    ) -> Result<serde_json::Value, TaskStoreError> {
        validate_backup(backup)?;
        let existing = self.read_file().await?;
        let ids = existing
            .tasks
            .iter()
            .map(|task| &task.id)
            .collect::<HashSet<_>>();
        Ok(
            serde_json::json!({"total":backup.tasks.len(),"conflicts":backup.tasks.iter().filter(|task|ids.contains(&task.id) || existing.deleted_task_ids.contains_key(&task.id)).count(),"deletedIds":existing.deleted_task_ids.keys().collect::<Vec<_>>(),"filesIncluded":false}),
        )
    }
    pub async fn import_backup(
        &self,
        backup: QueueBackup,
        output_dir: Option<PathBuf>,
    ) -> Result<usize, TaskStoreError> {
        validate_backup(&backup)?;
        if let Some(root) = &output_dir {
            if !root.is_absolute() || !root.is_dir() {
                return Err(std::io::Error::other("重定位目录必须是已存在的绝对目录").into());
            }
        }
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let mut ids = file
            .tasks
            .iter()
            .map(|task| task.id.clone())
            .collect::<HashSet<_>>();
        let mut count = 0;
        for mut task in backup.tasks {
            if !ids.insert(task.id.clone()) || file.deleted_task_ids.contains_key(&task.id) {
                continue;
            }
            // 作者: long。备份不包含进程句柄或文件本体，导入不自动下载；既有任务与删除记录优先，避免复活历史任务。
            task.set_state(DownloadState::Paused);
            task.current_speed_bytes_per_second = 0;
            if let Some(root) = &output_dir {
                task.output_dir = root.clone();
                task.completed_output_path = None;
                task.hls_pending_finalize = false;
                task.downloaded_bytes = 0;
                task.total_bytes = None;
                task.finished_at_ms = None;
                task.started_at_ms = None;
            }
            file.tasks.push(task);
            count += 1;
        }
        if count > 0 {
            self.write_file(&file).await?;
        }
        Ok(count)
    }
    pub async fn diagnostics(&self) -> Result<serde_json::Value, TaskStoreError> {
        let tasks = self.list().await?;
        // 作者: long。诊断只导出枚举、计数和字节指标；链接、文件名、路径、凭据和原始错误都不进入诊断包。
        Ok(
            serde_json::json!({"version":env!("CARGO_PKG_VERSION"),"taskCount":tasks.len(),"tasks":tasks.iter().map(|task|serde_json::json!({"protocol":task.protocol,"state":task.state,"downloadedBytes":task.downloaded_bytes,"totalBytes":task.total_bytes,"hasError":task.error.is_some(),"files":task.torrent_files.len()})).collect::<Vec<_>>() }),
        )
    }
}

pub(super) fn validate_backup(backup: &QueueBackup) -> Result<(), TaskStoreError> {
    if backup.format != "fluxdown-queue"
        || backup.version != 1
        || backup.tasks.len() > MAX_BACKUP_TASKS
    {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "不支持的备份格式或任务数量超过 10000",
        )
        .into());
    }
    let mut ids = HashSet::new();
    for task in &backup.tasks {
        if task.id.is_empty()
            || task.scheduled_at_ms.is_some_and(|at| at > 253402300799000)
            || task.output_owner.as_ref().is_some_and(|owner| {
                owner.len() != 64 || !owner.bytes().all(|byte| byte.is_ascii_hexdigit())
            })
            || task.id.len() > 256
            || !ids.insert(&task.id)
            || task.source.len() > 8192
            || task.protocol == crate::Protocol::Unknown
            || task.protocol != crate::detect_protocol(&task.source)
            || !task.output_dir.is_absolute()
            || task.torrent_files.len() > 100000
            || task.completed_output_path.as_ref().is_some_and(|path| {
                !safe_relative(path)
                    && !(matches!(
                        task.protocol,
                        crate::Protocol::Torrent | crate::Protocol::Magnet
                    ) && (path.as_os_str().is_empty() || path == Path::new(".")))
            })
            || task.file_name.as_ref().is_some_and(|name| {
                !safe_relative(Path::new(name)) || Path::new(name).components().count() != 1
            })
            || task
                .torrent_files
                .iter()
                .any(|file| !safe_relative(Path::new(&file.path)))
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "备份含重复 ID 或无效任务",
            )
            .into());
        }
    }
    // 作者: long。只计数不缓存序列化结果，防止检查备份大小时再复制一份大型文件清单。
    struct BoundedSize(usize);
    impl std::io::Write for BoundedSize {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.0 = self.0.saturating_add(bytes.len());
            if self.0 > MAX_BACKUP_BYTES {
                return Err(std::io::Error::other("备份超过 32 MiB"));
            }
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    serde_json::to_writer(&mut BoundedSize(0), backup)?;
    Ok(())
}

fn safe_relative(path: &Path) -> bool {
    !path.as_os_str().is_empty()
        && path
            .components()
            .all(|part| matches!(part, std::path::Component::Normal(_)))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn export_rejects_queue_that_cannot_be_imported() {
        let root = tempfile::tempdir().unwrap();
        let store = TaskStore::new(root.path().join("queue.json"));
        let task = crate::DownloadTask::from_request(crate::DownloadRequest::new(
            "https://example.test/a",
            root.path(),
        ));
        let mut tasks = (0..MAX_BACKUP_TASKS)
            .map(|index| {
                let mut value = task.clone();
                value.id = format!("task-{index}");
                value
            })
            .collect::<Vec<_>>();
        store.upsert_many(tasks.clone()).await.unwrap();
        assert_eq!(
            store.export_backup().await.unwrap().tasks.len(),
            MAX_BACKUP_TASKS
        );
        let mut extra = task;
        extra.id = "extra".into();
        tasks.push(extra.clone());
        store.upsert(extra).await.unwrap();
        assert!(store.export_backup().await.is_err());
        let backup = QueueBackup {
            format: "fluxdown-queue".into(),
            version: 1,
            tasks,
        };
        assert!(store.preview_backup(&backup).await.is_err());
    }
    #[tokio::test]
    async fn restored_queue_skips_deleted_ids_and_resets_relocated_media() {
        let root = tempfile::tempdir().unwrap();
        let store = TaskStore::new(root.path().join("queue.json"));
        let task = store
            .enqueue(crate::DownloadRequest::new(
                "https://example.test/main.m3u8",
                root.path(),
            ))
            .await
            .unwrap();
        let backup = store.export_backup().await.unwrap();
        store.remove(&task.id).await.unwrap();
        assert_eq!(store.preview_backup(&backup).await.unwrap()["conflicts"], 1);
        assert_eq!(store.import_backup(backup, None).await.unwrap(), 0);
        let mut task = crate::DownloadTask::from_request(crate::DownloadRequest::new(
            "https://example.test/main.m3u8",
            root.path(),
        ));
        task.hls_pending_finalize = true;
        task.downloaded_bytes = 123;
        task.total_bytes = Some(123);
        task.completed_output_path = Some("main.hlsbundle".into());
        let backup = QueueBackup {
            format: "fluxdown-queue".into(),
            version: 1,
            tasks: vec![task.clone()],
        };
        assert_eq!(
            store
                .import_backup(backup, Some(root.path().to_path_buf()))
                .await
                .unwrap(),
            1
        );
        let imported = store.get(&task.id).await.unwrap();
        assert_eq!(imported.state, DownloadState::Paused);
        assert!(!imported.hls_pending_finalize);
        assert_eq!(imported.downloaded_bytes, 0);
        assert!(imported.completed_output_path.is_none());
    }
    #[tokio::test]
    async fn malformed_backup_does_not_partially_import() {
        let root = tempfile::tempdir().unwrap();
        let store = TaskStore::new(root.path().join("queue.json"));
        let first = crate::DownloadTask::from_request(crate::DownloadRequest::new(
            "https://example.test/a",
            root.path(),
        ));
        let mut bad = first.clone();
        bad.id = "bad".into();
        bad.completed_output_path = Some("../outside".into());
        let backup = QueueBackup {
            format: "fluxdown-queue".into(),
            version: 1,
            tasks: vec![first, bad],
        };
        assert!(store.import_backup(backup, None).await.is_err());
        assert!(store.list().await.unwrap().is_empty());
    }
}
