use super::*;
use std::io::Read;

#[derive(Serialize, Deserialize)]
struct RestoreJournal {
    version: u32,
    mobile_path: PathBuf,
    native_before: Option<String>,
    mobile_before: Option<String>,
}

pub(super) fn journal_path(path: &Path) -> PathBuf {
    let mut name = path.as_os_str().to_os_string();
    name.push(".restore-pending.json");
    name.into()
}

fn read_existing(path: &Path) -> std::io::Result<Option<String>> {
    reject_store_symlink(path)?;
    match std::fs::read_to_string(path) {
        Ok(value) => Ok(Some(value)),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn mobile_lock(path: &Path) -> std::io::Result<std::fs::File> {
    if !path.is_absolute() || path.file_name().and_then(|v| v.to_str()) != Some("queue.json") {
        return Err(std::io::Error::other("移动投影路径无效"));
    }
    reject_store_symlink(path)?;
    std::fs::create_dir_all(path.parent().unwrap())?;
    let lock = crate::safe_output::open(&path.with_extension("json.lock"), true, false)?;
    lock_store_file(&lock)?;
    Ok(lock)
}

fn validate_mobile_path(native: &Path, mobile: &Path) -> std::io::Result<()> {
    let native = std::path::absolute(native)?;
    let mobile = std::path::absolute(mobile)?;
    let parent = native
        .parent()
        .ok_or_else(|| std::io::Error::other("队列路径无父目录"))?;
    let mobile_parent = mobile
        .parent()
        .ok_or_else(|| std::io::Error::other("移动队列路径无父目录"))?;
    let relative = mobile
        .strip_prefix(parent)
        .map_err(|_| std::io::Error::other("移动队列不在应用数据目录内"))?;
    // 作者: long。事务记录只能操作同一应用目录的移动投影，损坏 journal 不能指向其他目录的 queue.json。
    if relative != Path::new("queue.json") && relative != Path::new("fluxdown/queue.json") {
        return Err(std::io::Error::other(
            "移动投影必须位于原生队列的应用数据目录",
        ));
    }
    std::fs::create_dir_all(mobile_parent)?;
    let native_parent = std::fs::canonicalize(parent)?;
    let mobile_parent = std::fs::canonicalize(mobile_parent)?;
    if mobile_parent != native_parent && mobile_parent != native_parent.join("fluxdown") {
        return Err(std::io::Error::other("移动投影真实路径超出应用数据目录"));
    }
    crate::safe_output::prepare_parent(parent, &mobile)?;
    Ok(())
}

fn restore_file(path: &Path, before: &Option<String>) -> std::io::Result<()> {
    if let Some(bytes) = before {
        persist_atomically(path, bytes.as_bytes())
    } else {
        reject_store_symlink(path)?;
        match std::fs::remove_file(path) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error),
        }
    }
}

fn rollback(path: &Path, journal: &RestoreJournal) -> std::io::Result<()> {
    restore_file(path, &journal.native_before)?;
    restore_file(&journal.mobile_path, &journal.mobile_before)?;
    std::fs::remove_file(journal_path(path))
}

fn commit_restore(
    native_path: &Path,
    journal: &RestoreJournal,
    native_bytes: &[u8],
    mobile_bytes: &[u8],
    publish: impl Fn(&Path, &[u8]) -> std::io::Result<()>,
) -> std::io::Result<()> {
    let journal_bytes = serde_json::to_vec(journal)?;
    if journal_bytes.len() > 128 * 1024 * 1024 {
        return Err(std::io::Error::other("当前队列过大，无法安全建立恢复事务"));
    }
    // 作者: long。两份队列持锁期间先保存回滚记录，最后删除 marker 才提交；任意一步失败都保留恢复入口。
    persist_atomically(&journal_path(native_path), &journal_bytes)?;
    let result = (|| -> std::io::Result<()> {
        publish(native_path, native_bytes)?;
        publish(&journal.mobile_path, mobile_bytes)?;
        std::fs::remove_file(journal_path(native_path))
    })();
    if let Err(error) = result {
        rollback(native_path, journal).map_err(|recovery| {
            std::io::Error::other(format!(
                "恢复失败：{error}；自动回滚未完成：{recovery}，重启后重试"
            ))
        })?;
        return Err(error);
    }
    Ok(())
}

pub(super) fn recover_locked(path: &Path) -> std::io::Result<()> {
    let marker = journal_path(path);
    if !marker.exists() {
        return Ok(());
    }
    let file = crate::safe_output::open(&marker, false, false)?;
    let mut bytes = Vec::new();
    file.take(128 * 1024 * 1024 + 1).read_to_end(&mut bytes)?;
    if bytes.len() > 128 * 1024 * 1024 {
        return Err(std::io::Error::other("恢复记录过大"));
    }
    let journal: RestoreJournal = serde_json::from_slice(&bytes)?;
    if journal.version != 1 || journal.mobile_path == path {
        return Err(std::io::Error::other("恢复记录版本或路径无效"));
    }
    validate_mobile_path(path, &journal.mobile_path)?;
    let _mobile = mobile_lock(&journal.mobile_path)?;
    // 作者: long。所有 native 写入先恢复未提交事务，系统锁阻止其他进程插入新任务后再被旧快照覆盖。
    rollback(path, &journal)
}

impl TaskStore {
    pub async fn recover_backup_restore(&self) -> Result<(), TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process = self.lock_for_write().await?;
        Ok(())
    }

    pub async fn import_mixed_backup(
        &self,
        backup: QueueBackup,
        mut native_candidates: Vec<DownloadTask>,
        output: Option<PathBuf>,
        mobile_path: PathBuf,
        mobile_tasks: Vec<serde_json::Value>,
    ) -> Result<usize, TaskStoreError> {
        maintenance::validate_backup(&backup)?;
        if backup.tasks.len() + native_candidates.len() + mobile_tasks.len()
            > maintenance::MAX_BACKUP_TASKS
        {
            return Err(std::io::Error::other("备份任务数量超过 10000").into());
        }
        let mut combined = backup;
        combined.tasks.append(&mut native_candidates);
        maintenance::validate_backup(&combined)?;
        if output
            .as_ref()
            .is_some_and(|root| !root.is_absolute() || !root.is_dir())
        {
            return Err(std::io::Error::other("重定位目录必须是已存在的绝对目录").into());
        }
        if mobile_path == self.path {
            return Err(std::io::Error::other("两份队列路径不能相同").into());
        }
        validate_mobile_path(&self.path, &mobile_path)?;
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process = self.lock_for_write().await?;
        let mut native = self.read_file().await?;
        if native
            .tasks
            .iter()
            .any(|task| task.state == DownloadState::Running)
        {
            return Err(std::io::Error::other("其他进程仍在下载，请先暂停再恢复备份").into());
        }
        let native_path = self.path.clone();
        tokio::task::spawn_blocking(move || -> Result<usize, TaskStoreError> {
            // 作者: long。异步调用方取消后阻塞写入仍可能继续，锁必须随写入线程持有到提交或回滚结束。
            let (_guard, _process) = (_guard, _process);
            let _mobile = mobile_lock(&mobile_path)?;
            let journal = RestoreJournal {
                version: 1,
                mobile_path: mobile_path.clone(),
                native_before: read_existing(&native_path)?,
                mobile_before: read_existing(&mobile_path)?,
            };
            let mut projection: serde_json::Value = match &journal.mobile_before {
                Some(text) => serde_json::from_str(text)?,
                None => serde_json::json!({"schemaVersion":1,"tasks":[],"deletedTaskIds":{}}),
            };
            if projection.is_array() {
                projection =
                    serde_json::json!({"schemaVersion":1,"tasks":projection,"deletedTaskIds":{}});
            }
            if projection["schemaVersion"] != 1 || !projection["tasks"].is_array() {
                return Err(std::io::Error::other("移动队列格式不支持").into());
            }
            let mut ids: HashSet<String> =
                native.tasks.iter().map(|task| task.id.clone()).collect();
            ids.extend(native.deleted_task_ids.keys().cloned());
            if let Some(deleted) = projection["deletedTaskIds"].as_object() {
                ids.extend(deleted.keys().cloned());
            }
            ids.extend(
                projection["tasks"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .filter_map(|task| task["id"].as_str().map(str::to_owned)),
            );
            let mut count = 0;
            for mut task in combined.tasks {
                if !ids.insert(task.id.clone()) {
                    continue;
                }
                task.set_state(DownloadState::Paused);
                task.current_speed_bytes_per_second = 0;
                if let Some(root) = &output {
                    task.output_dir = root.clone();
                    task.completed_output_path = None;
                    task.hls_pending_finalize = false;
                    task.downloaded_bytes = 0;
                    task.total_bytes = None;
                    task.finished_at_ms = None;
                    task.started_at_ms = None;
                }
                native.tasks.push(task);
                count += 1;
            }
            for task in mobile_tasks {
                let id = task["id"]
                    .as_str()
                    .filter(|id| !id.is_empty())
                    .ok_or_else(|| std::io::Error::other("移动备份缺少任务 ID"))?;
                if task["state"] != "paused" {
                    return Err(std::io::Error::other("恢复任务必须暂停").into());
                }
                if ids.insert(id.to_owned()) {
                    projection["tasks"].as_array_mut().unwrap().push(task);
                    count += 1;
                }
            }
            if count == 0 {
                return Ok(0);
            }
            let native_bytes = serde_json::to_vec(&native)?;
            let mobile_bytes = serde_json::to_vec(&projection)?;
            commit_restore(
                &native_path,
                &journal,
                &native_bytes,
                &mobile_bytes,
                persist_atomically,
            )?;
            Ok(count)
        })
        .await
        .map_err(|error| std::io::Error::other(error.to_string()))?
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn second_file_failure_rolls_back_native_and_mobile_before_returning_error() {
        let root = tempfile::tempdir().unwrap();
        let native = root.path().join("native.json");
        let mobile = root.path().join("queue.json");
        let before = RestoreJournal {
            version: 1,
            mobile_path: mobile.clone(),
            native_before: Some("native-old".into()),
            mobile_before: Some("mobile-old".into()),
        };
        std::fs::write(&native, "native-old").unwrap();
        std::fs::write(&mobile, "mobile-old").unwrap();
        let result = commit_restore(
            &native,
            &before,
            b"native-new",
            b"mobile-new",
            |path, bytes| {
                if path == mobile {
                    return Err(std::io::Error::other("injected disk failure"));
                }
                persist_atomically(path, bytes)
            },
        );
        assert!(result.is_err());
        assert_eq!(std::fs::read_to_string(&native).unwrap(), "native-old");
        assert_eq!(std::fs::read_to_string(&mobile).unwrap(), "mobile-old");
        assert!(!journal_path(&native).exists());
    }

    #[tokio::test]
    async fn interrupted_restore_recovers_before_next_writer_and_preserves_that_new_task() {
        let root = tempfile::tempdir().unwrap();
        let store = TaskStore::new(root.path().join("native.json"));
        let original = store
            .enqueue(DownloadRequest::new(
                "https://example.test/old",
                root.path(),
            ))
            .await
            .unwrap();
        let mobile = root.path().join("queue.json");
        let before = RestoreJournal {
            version: 1,
            mobile_path: mobile.clone(),
            native_before: read_existing(store.path()).unwrap(),
            mobile_before: None,
        };
        persist_atomically(
            &journal_path(store.path()),
            &serde_json::to_vec(&before).unwrap(),
        )
        .unwrap();
        persist_atomically(
            store.path(),
            &serde_json::to_vec(&TaskStoreFile::default()).unwrap(),
        )
        .unwrap();
        std::fs::write(&mobile, "half-import").unwrap();
        assert!(store.list().await.is_err());
        let new = store
            .enqueue(DownloadRequest::new(
                "https://example.test/new",
                root.path(),
            ))
            .await
            .unwrap();
        assert!(!mobile.exists());
        let ids: HashSet<_> = store
            .list()
            .await
            .unwrap()
            .into_iter()
            .map(|task| task.id)
            .collect();
        assert_eq!(ids, HashSet::from([original.id, new.id]));
        store.recover_backup_restore().await.unwrap();
        assert_eq!(store.list().await.unwrap().len(), 2);
    }

    #[tokio::test]
    async fn mixed_restore_is_idempotent_and_preserves_both_tombstone_sets() {
        let root = tempfile::tempdir().unwrap();
        let store = TaskStore::new(root.path().join("native.json"));
        let removed = store
            .enqueue(DownloadRequest::new(
                "https://example.test/gone",
                root.path(),
            ))
            .await
            .unwrap();
        store.remove_many(&[removed.id.clone()]).await.unwrap();
        let mobile = root.path().join("queue.json");
        std::fs::write(
            &mobile,
            r#"{"schemaVersion":1,"tasks":[],"deletedTaskIds":{"mobile-gone":1}}"#,
        )
        .unwrap();
        let added = DownloadTask::from_request(DownloadRequest::new(
            "https://example.test/new",
            root.path(),
        ));
        for expected in [2, 0] {
            let backup = QueueBackup {
                format: "fluxdown-queue".into(),
                version: 1,
                tasks: vec![removed.clone(), added.clone()],
            };
            let count = store
                .import_mixed_backup(
                    backup,
                    vec![],
                    None,
                    mobile.clone(),
                    vec![
                        serde_json::json!({"id":"mobile-new","state":"paused"}),
                        serde_json::json!({"id":"mobile-gone","state":"paused"}),
                    ],
                )
                .await
                .unwrap();
            assert_eq!(count, expected);
        }
        assert_eq!(store.list().await.unwrap().len(), 1);
        let value: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(mobile).unwrap()).unwrap();
        assert_eq!(value["tasks"].as_array().unwrap().len(), 1);
        assert_eq!(value["tasks"][0]["id"], "mobile-new");
    }
}
