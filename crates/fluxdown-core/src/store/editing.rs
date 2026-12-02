use super::*;
use crate::{Protocol, detect_protocol, sanitize_download_file_name, support_status};
use sha2::{Digest, Sha256};

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskEdit {
    pub id: String,
    pub revision: u64,
    pub source: String,
    pub file_name: String,
    pub output_dir: PathBuf,
    pub scheduled_at_ms: Option<u64>,
}

impl TaskStore {
    /// 作者: long。旧记录缺少创建目录，只接受用户明确指定的基准，不根据本次 CLI 的工作目录猜测。
    pub async fn bind_legacy_paths(
        &self,
        id: &str,
        revision: u64,
        base: PathBuf,
    ) -> Result<DownloadTask, TaskStoreError> {
        if !base.is_absolute() || !base.is_dir() {
            return Err(std::io::Error::other("原工作目录必须是已存在的绝对目录").into());
        }
        let _execution = self
            .try_lock_task(id)
            .await?
            .ok_or_else(|| std::io::Error::other("下载仍在停止，请稍后绑定目录"))?;
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let task = file
            .tasks
            .iter_mut()
            .find(|task| task.id == id)
            .ok_or_else(|| TaskStoreError::NotFound(id.to_owned()))?;
        if task.state == DownloadState::Running || task.revision != revision {
            return Err(std::io::Error::other("任务状态已变化，请重新读取后绑定目录").into());
        }
        let mut changed = false;
        if task.output_dir.is_relative() {
            task.output_dir = std::path::absolute(base.join(&task.output_dir))?;
            changed = true;
        }
        if task.protocol == Protocol::Torrent
            && url::Url::parse(&task.source).is_err()
            && Path::new(&task.source).is_relative()
        {
            // 作者: long。路径绑定不换资源，已有文件仍归原任务所有；不重置断点或进度。
            task.output_owner.get_or_insert_with(|| {
                format!(
                    "{:x}",
                    Sha256::digest(format!("{}\n{}", task.id, task.source))
                )
            });
            task.source = std::path::absolute(base.join(&task.source))?
                .to_string_lossy()
                .into_owned();
            changed = true;
        }
        if changed {
            task.revision = task.revision.saturating_add(1);
            task.updated_at_ms = now_ms().max(task.updated_at_ms.saturating_add(1));
        }
        let bound = task.clone();
        if changed {
            self.write_file(&file).await?;
        }
        Ok(bound)
    }

    /// 作者: long。宿主在并发已满时也能按版本取消预约并排队，不能绕过较新的用户暂停。
    pub async fn prepare_manual_start(
        &self,
        expected: &DownloadTask,
    ) -> Result<Option<DownloadTask>, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let Some(task) = file.tasks.iter_mut().find(|task| task.id == expected.id) else {
            return Ok(None);
        };
        // 作者: long。旧的“开始”请求不能抹掉用户随后设置的暂停或预约，只有同一版本才能解除时间限制。
        if task.revision != expected.revision
            || task.updated_at_ms != expected.updated_at_ms
            || !matches!(
                task.state,
                DownloadState::Queued | DownloadState::Paused | DownloadState::Failed
            )
        {
            return Ok(None);
        }
        task.scheduled_at_ms = None;
        task.set_state(DownloadState::Queued);
        let task = task.clone();
        self.write_file(&file).await?;
        Ok(Some(task))
    }

    pub async fn edit_task(&self, edit: TaskEdit) -> Result<DownloadTask, TaskStoreError> {
        // 作者: long。暂停状态可能先于网络收尾落盘，必须拿到执行锁后才能变更资源和产物定位。
        let _execution = self
            .try_lock_task(&edit.id)
            .await?
            .ok_or_else(|| std::io::Error::other("下载仍在停止，请稍后保存"))?;
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let task = file
            .tasks
            .iter_mut()
            .find(|task| task.id == edit.id)
            .ok_or_else(|| TaskStoreError::NotFound(edit.id.clone()))?;
        if !matches!(
            task.state,
            DownloadState::Queued | DownloadState::Paused | DownloadState::Failed
        ) || task.revision != edit.revision
        {
            return Err(
                std::io::Error::other("任务状态已变化，请关闭后重新编辑；请先暂停下载").into(),
            );
        }
        let source = edit.source.trim();
        let name = edit.file_name.trim();
        let protocol = detect_protocol(source);
        if source.is_empty()
            || source.len() > 8192
            || protocol == Protocol::Unknown
            || (!edit.output_dir.is_absolute() && edit.output_dir != task.output_dir)
            || name.is_empty()
            || sanitize_download_file_name(name, "download.bin") != name
        {
            return Err(std::io::Error::other("请填写有效链接、单个文件名和绝对保存路径").into());
        }
        if let Some(at) = edit.scheduled_at_ms {
            if u128::from(at) <= now_ms() || at > 253402300799000 {
                return Err(std::io::Error::other("预约时间必须晚于当前时间").into());
            }
        }
        let source_changed = task.source != source;
        let destination_changed =
            task.output_dir != edit.output_dir || task.file_name.as_deref() != Some(name);
        if destination_changed
            && (task.output_owner.is_some()
                || task.started_at_ms.is_some()
                || task.downloaded_bytes > 0
                || task.completed_output_path.is_some())
        {
            return Err(std::io::Error::other(
                "任务已有下载数据，暂不能更改文件名或保存位置；请先管理原文件后新建任务",
            )
            .into());
        }
        if destination_changed && !edit.output_dir.is_dir() {
            return Err(std::io::Error::other("保存位置必须是已存在的目录").into());
        }
        if matches!(task.protocol, Protocol::Torrent | Protocol::Magnet)
            && task.file_name.as_deref() != Some(name)
        {
            return Err(
                std::io::Error::other("Torrent 文件名称由资源清单决定，不能直接重命名").into(),
            );
        }
        // 作者: long。跨协议与多文件资源需重新确认元数据，普通编辑不能复用旧 Torrent 索引或凭据范围。
        let same_family = protocol == task.protocol
            || matches!(
                (task.protocol, protocol),
                (Protocol::Http, Protocol::Https)
                    | (Protocol::Https, Protocol::Http)
                    | (Protocol::Ftp, Protocol::Ftps)
                    | (Protocol::Ftps, Protocol::Ftp)
                    | (Protocol::Webdav, Protocol::Webdavs)
                    | (Protocol::Webdavs, Protocol::Webdav)
            );
        if source_changed
            && (!same_family
                || matches!(
                    protocol,
                    Protocol::Torrent | Protocol::Magnet | Protocol::Ed2k
                ))
        {
            return Err(
                std::io::Error::other("此资源更换链接需要新建任务并重新确认下载内容").into(),
            );
        }
        if task.hls_pending_finalize && (source_changed || destination_changed) {
            return Err(
                std::io::Error::other("媒体正在等待封装，请先完成封装再更改下载内容").into(),
            );
        }
        if source_changed && task.credential_ref.is_some() {
            let endpoint = |source: &str| {
                url::Url::parse(source).ok().map(|url| {
                    (
                        url.scheme().to_owned(),
                        url.host_str().map(str::to_owned),
                        url.port_or_known_default(),
                        url.username().to_owned(),
                    )
                })
            };
            if endpoint(&task.source) != endpoint(source) {
                return Err(std::io::Error::other(
                    "使用已保存凭据的任务不能直接更换服务器，请新建任务确认凭据",
                )
                .into());
            }
        }
        if source_changed {
            // 作者: long。从未执行的草稿没有旧文件；已执行任务保留最初归属，重复换链接仍指向同一份产物。
            if task.started_at_ms.is_some()
                || task.downloaded_bytes > 0
                || task.completed_output_path.is_some()
            {
                task.output_owner.get_or_insert_with(|| {
                    format!(
                        "{:x}",
                        Sha256::digest(format!("{}\n{}", task.id, task.source))
                    )
                });
            }
            task.source = source.to_owned();
            task.protocol = protocol;
            task.support = support_status(protocol);
            // 作者: long。新链接不继承旧 HLS 清晰度和音轨；用户的校验摘要仍需满足，断点由引擎再次验证身份。
            task.hls_variant_index = None;
            task.hls_audio_language = None;
        }
        if source_changed || destination_changed {
            // 作者: long。编辑不删除或搬移旧文件；新目标从零显示，原路径仍受归属保护。
            task.reset_for_restart();
            task.restart_pending = false;
        }
        task.output_dir = edit.output_dir;
        task.file_name = Some(name.to_owned());
        task.set_state(if edit.scheduled_at_ms.is_some() {
            DownloadState::Queued
        } else {
            DownloadState::Paused
        });
        task.scheduled_at_ms = edit.scheduled_at_ms;
        let edited = task.clone();
        self.write_file(&file).await?;
        Ok(edited)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn unbound_legacy_paths_are_rejected_by_shared_runner_without_writing_output() {
        let root = tempfile::tempdir().unwrap();
        let store = TaskStore::new(root.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new("https://example.invalid/legacy", "."))
            .await
            .unwrap();
        let error = crate::QueueRunner::new(store.clone())
            .run_task(&task.id)
            .await
            .unwrap_err();
        assert!(error.to_string().contains("bind-paths"));
        assert_eq!(
            store.get(&task.id).await.unwrap().state,
            DownloadState::Queued
        );
    }
    #[tokio::test]
    async fn stale_manual_start_preserves_new_pause_and_schedule() {
        let root = tempfile::tempdir().unwrap();
        let store = TaskStore::new(root.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new(
                "https://example.test/a.bin",
                root.path(),
            ))
            .await
            .unwrap();
        let failed = store
            .set_state(&task.id, DownloadState::Failed)
            .await
            .unwrap();
        let paused = store
            .set_state(&task.id, DownloadState::Paused)
            .await
            .unwrap();
        assert!(store.prepare_manual_start(&failed).await.unwrap().is_none());
        let mut change = edit(&paused);
        change.scheduled_at_ms = Some(now_ms() as u64 + 3600000);
        let future = store.edit_task(change).await.unwrap();
        assert!(store.prepare_manual_start(&paused).await.unwrap().is_none());
        assert_eq!(
            store.get(&task.id).await.unwrap().scheduled_at_ms,
            future.scheduled_at_ms
        );
        assert_eq!(
            store
                .prepare_manual_start(&future)
                .await
                .unwrap()
                .unwrap()
                .scheduled_at_ms,
            None
        );
    }
    fn edit(task: &DownloadTask) -> TaskEdit {
        TaskEdit {
            id: task.id.clone(),
            revision: task.revision,
            source: task.source.clone(),
            file_name: task.file_name.clone().unwrap(),
            output_dir: task.output_dir.clone(),
            scheduled_at_ms: None,
        }
    }
    #[tokio::test]
    async fn edit_preserves_ownership_and_rejects_stale_or_active_execution() {
        let root = tempfile::tempdir().unwrap();
        let store = TaskStore::new(root.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new(
                "https://example.test/a.bin",
                root.path(),
            ))
            .await
            .unwrap();
        let task = store
            .set_state(&task.id, DownloadState::Running)
            .await
            .unwrap();
        assert!(store.edit_task(edit(&task)).await.is_err());
        let task = store
            .set_state(&task.id, DownloadState::Paused)
            .await
            .unwrap();
        let guard = store.try_lock_task(&task.id).await.unwrap().unwrap();
        assert!(store.edit_task(edit(&task)).await.is_err());
        drop(guard);
        let mut change = edit(&task);
        change.source = "https://example.test/b.bin".into();
        let saved = store.edit_task(change).await.unwrap();
        assert_eq!(saved.state, DownloadState::Paused);
        assert_eq!(
            saved.output_owner,
            Some(format!(
                "{:x}",
                Sha256::digest(format!("{}\n{}", task.id, task.source))
            ))
        );
        assert!(store.edit_task(edit(&task)).await.is_err());
        assert_eq!(
            store.edit_task(edit(&saved)).await.unwrap().output_owner,
            saved.output_owner
        );
    }
    #[tokio::test]
    async fn future_schedule_blocks_scanning_and_direct_claim_until_due() {
        let root = tempfile::tempdir().unwrap();
        let store = TaskStore::new(root.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new(
                "https://example.test/a.bin",
                root.path(),
            ))
            .await
            .unwrap();
        let task = store
            .set_state(&task.id, DownloadState::Paused)
            .await
            .unwrap();
        let mut change = edit(&task);
        change.scheduled_at_ms = Some(now_ms() as u64 + 3600000);
        let future = store.edit_task(change).await.unwrap();
        assert!(store.scheduling_snapshot().await.unwrap().is_empty());
        assert!(
            store
                .claim_task(&future, false, Some(5))
                .await
                .unwrap()
                .is_none()
        );
        let mut due = future.clone();
        due.scheduled_at_ms = Some(1);
        store.update(due.clone()).await.unwrap();
        assert_eq!(store.scheduling_snapshot().await.unwrap().len(), 1);
        assert!(
            store
                .claim_task(&due, false, Some(5))
                .await
                .unwrap()
                .is_some()
        );
        let paused = store
            .set_state(&due.id, DownloadState::Paused)
            .await
            .unwrap();
        assert_eq!(
            store.scheduling_snapshot().await.unwrap(),
            vec![(paused.id.clone(), DownloadState::Paused)]
        );
        let resumed = store
            .set_state(&paused.id, DownloadState::Queued)
            .await
            .unwrap();
        assert_eq!(resumed.scheduled_at_ms, None);
    }
}
