use super::*;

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
        let mut tasks = self.list().await?;
        let cwd = std::env::current_dir()?;
        for task in &mut tasks {
            if task.output_dir.is_relative() {
                task.output_dir = cwd.join(&task.output_dir);
            }
        }
        Ok(QueueBackup {
            format: "fluxdown-queue".into(),
            version: 1,
            tasks,
        })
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

fn validate_backup(backup: &QueueBackup) -> Result<(), TaskStoreError> {
    if backup.format != "fluxdown-queue" || backup.version != 1 || backup.tasks.len() > 10000 {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "不支持的备份格式或任务数量超过 10000",
        )
        .into());
    }
    let mut ids = HashSet::new();
    for task in &backup.tasks {
        if task.id.is_empty()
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
