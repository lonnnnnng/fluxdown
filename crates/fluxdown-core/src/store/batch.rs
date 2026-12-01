use super::*;

pub(crate) struct ProgressUpdate {
    pub id: String,
    pub downloaded: u64,
    pub total: Option<u64>,
    pub speed: u64,
    pub cancel: crate::CancelToken,
}

impl TaskStore {
    pub async fn operate_many(
        &self,
        ids: &[String],
        action: &str,
    ) -> Result<Vec<DownloadTask>, TaskStoreError> {
        if !matches!(
            action,
            "pause" | "resume" | "retry" | "high" | "normal" | "low" | "first" | "last"
        ) {
            return Err(
                std::io::Error::new(std::io::ErrorKind::InvalidInput, "不支持的批量操作").into(),
            );
        }
        let ids = ids.iter().collect::<HashSet<_>>();
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let order = |task: &DownloadTask| {
            if task.queue_order == 0 {
                task.created_at_ms.min(i64::MAX as u128) as i64
            } else {
                task.queue_order
            }
        };
        let mut first = file
            .tasks
            .iter()
            .map(order)
            .min()
            .unwrap_or(0)
            .saturating_sub(ids.len() as i64);
        let mut last = file.tasks.iter().map(order).max().unwrap_or(0);
        let mut changed = Vec::new();
        for task in &mut file.tasks {
            if !ids.contains(&task.id) {
                continue;
            }
            let next = match action {
                "pause" if matches!(task.state, DownloadState::Queued | DownloadState::Running) => {
                    Some(DownloadState::Paused)
                }
                "resume" if task.state == DownloadState::Paused => Some(DownloadState::Queued),
                "retry" if task.state == DownloadState::Failed => Some(DownloadState::Queued),
                "high" | "normal" | "low" | "first" | "last"
                    if matches!(
                        task.state,
                        DownloadState::Queued | DownloadState::Paused | DownloadState::Failed
                    ) =>
                {
                    Some(task.state)
                }
                _ => None,
            };
            if let Some(next) = next {
                if matches!(action, "resume" | "retry") {
                    task.scheduled_at_ms = None;
                }
                // 作者: long。批量重试保留断点；完成任务不会被“继续/重试”意外重下，优先级只影响未启动任务。
                match action {
                    "high" => task.queue_priority = 1,
                    "normal" => task.queue_priority = 0,
                    "low" => task.queue_priority = -1,
                    "first" => {
                        task.queue_order = first;
                        first = first.saturating_add(1);
                    }
                    "last" => {
                        last = last.saturating_add(1);
                        task.queue_order = last;
                    }
                    _ => {}
                }
                if next != task.state {
                    task.set_state(next);
                } else {
                    task.revision = task.revision.saturating_add(1);
                    task.updated_at_ms = now_ms().max(task.updated_at_ms.saturating_add(1));
                }
                changed.push(task.clone());
            }
        }
        if !changed.is_empty() {
            self.write_file(&file).await?;
        }
        Ok(changed)
    }
    pub(crate) async fn apply_progress_batch(
        &self,
        updates: &[ProgressUpdate],
    ) -> Result<Vec<bool>, TaskStoreError> {
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let indices = file
            .tasks
            .iter()
            .enumerate()
            .map(|(index, task)| (task.id.clone(), index))
            .collect::<HashMap<_, _>>();
        let mut applied = Vec::with_capacity(updates.len());
        for update in updates {
            let task = indices.get(&update.id).map(|index| &mut file.tasks[*index]);
            if let Some(task) = task.filter(|task| {
                task.state == DownloadState::Running && !update.cancel.is_cancelled()
            }) {
                // 作者: long。批量提交仍在同一锁内仲裁暂停/删除，取消的旧执行不能污染刚开始的新一轮。
                task.restart_pending = false;
                task.set_progress_with_speed(update.downloaded, update.total, update.speed);
                applied.push(true);
            } else {
                applied.push(false);
            }
        }
        if applied.iter().any(|applied| *applied) {
            self.write_file(&file).await?;
        }
        Ok(applied)
    }

    pub async fn remove_many(&self, ids: &[String]) -> Result<Vec<DownloadTask>, TaskStoreError> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        let ids = ids.iter().collect::<HashSet<_>>();
        let _guard = TASK_STORE_WRITE_LOCK.lock().await;
        let _process_guard = self.lock_for_write().await?;
        let mut file = self.read_file().await?;
        let mut removed = Vec::new();
        let mut remaining = Vec::with_capacity(file.tasks.len());
        let deleted_at = now_ms();
        for task in file.tasks {
            if ids.contains(&task.id) {
                // 作者: long。即使任务时钟领先，也不能让删除前的晚到快照越过删除标记。
                file.deleted_task_ids
                    .insert(task.id.clone(), deleted_at.max(task.updated_at_ms));
                removed.push(task);
            } else {
                remaining.push(task);
            }
        }
        file.tasks = remaining;
        let mut changed = !removed.is_empty();
        for id in ids {
            if let std::collections::btree_map::Entry::Vacant(entry) =
                file.deleted_task_ids.entry(id.clone())
            {
                entry.insert(deleted_at);
                changed = true;
            }
        }
        // 作者: long。已确认的删除保留原标记，重启重放和重复点击都不能刷新时间并重写整库。
        if changed {
            self.write_file(&file).await?;
        }
        Ok(removed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn batch_priority_order_and_state_actions_preserve_finished_tasks() {
        let temp = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp.path().join("queue.json"));
        let mut tasks = Vec::new();
        for index in 0..3 {
            let mut task = DownloadTask::from_request(DownloadRequest::new(
                format!("https://example.test/{index}"),
                temp.path(),
            ));
            task.created_at_ms = now_ms() + index;
            task.queue_order = task.created_at_ms as i64;
            tasks.push(store.upsert(task).await.unwrap());
        }
        assert_eq!(store.scheduling_snapshot().await.unwrap()[0].0, tasks[0].id);
        store
            .operate_many(&[tasks[2].id.clone()], "high")
            .await
            .unwrap();
        assert_eq!(store.scheduling_snapshot().await.unwrap()[0].0, tasks[2].id);
        store
            .operate_many(&[tasks[2].id.clone()], "normal")
            .await
            .unwrap();
        store
            .operate_many(&[tasks[1].id.clone()], "first")
            .await
            .unwrap();
        assert_eq!(store.scheduling_snapshot().await.unwrap()[0].0, tasks[1].id);
        store
            .set_state(&tasks[1].id, DownloadState::Finished)
            .await
            .unwrap();
        let changed = store
            .operate_many(
                &tasks.iter().map(|task| task.id.clone()).collect::<Vec<_>>(),
                "pause",
            )
            .await
            .unwrap();
        assert_eq!(changed.len(), 2);
        assert_eq!(
            store.get(&tasks[1].id).await.unwrap().state,
            DownloadState::Finished
        );
        assert_eq!(
            store
                .operate_many(&[tasks[0].id.clone()], "resume")
                .await
                .unwrap()[0]
                .state,
            DownloadState::Queued
        );
    }

    #[tokio::test]
    async fn progress_batch_preserves_pause_deletion_and_cancelled_attempt() {
        let temp = tempfile::tempdir().unwrap();
        let store = TaskStore::new(temp.path().join("queue.json"));
        let mut tasks = Vec::new();
        for _ in 0..4 {
            let task = store
                .enqueue(DownloadRequest::new(
                    "https://example.test/file",
                    temp.path(),
                ))
                .await
                .unwrap();
            tasks.push(
                store
                    .set_state(&task.id, DownloadState::Running)
                    .await
                    .unwrap(),
            );
        }
        store
            .set_state(&tasks[1].id, DownloadState::Paused)
            .await
            .unwrap();
        store.remove(&tasks[2].id).await.unwrap();
        let updates = tasks
            .iter()
            .map(|task| ProgressUpdate {
                id: task.id.clone(),
                downloaded: 42,
                total: Some(100),
                speed: 7,
                cancel: crate::CancelToken::default(),
            })
            .collect::<Vec<_>>();
        updates[3].cancel.cancel();
        assert_eq!(
            store.apply_progress_batch(&updates).await.unwrap(),
            [true, false, false, false]
        );
        assert_eq!(store.get(&tasks[0].id).await.unwrap().downloaded_bytes, 42);
        assert_eq!(
            store.get(&tasks[1].id).await.unwrap().state,
            DownloadState::Paused
        );
        assert_eq!(store.get(&tasks[3].id).await.unwrap().downloaded_bytes, 0);
        assert_eq!(store.list().await.unwrap().len(), 3);
    }

    #[tokio::test]
    async fn bulk_delete_is_idempotent_and_keeps_tombstones() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("queue.json");
        let store = TaskStore::new(&path);
        let first = store
            .enqueue(DownloadRequest::new("https://example.test/a", temp.path()))
            .await
            .unwrap();
        let second = store
            .enqueue(DownloadRequest::new("https://example.test/b", temp.path()))
            .await
            .unwrap();
        let ids = vec![
            first.id.clone(),
            second.id.clone(),
            first.id.clone(),
            "missing".into(),
        ];
        assert_eq!(store.remove_many(&ids).await.unwrap().len(), 2);
        let bytes = fs::read(&path).await.unwrap();
        let modified = std::fs::metadata(&path).unwrap().modified().unwrap();
        assert!(store.remove_many(&ids).await.unwrap().is_empty());
        assert!(matches!(
            store.remove(&first.id).await,
            Err(TaskStoreError::NotFound(_))
        ));
        assert_eq!(fs::read(&path).await.unwrap(), bytes);
        assert_eq!(
            std::fs::metadata(&path).unwrap().modified().unwrap(),
            modified
        );
        store.upsert(first).await.unwrap();
        assert!(store.list().await.unwrap().is_empty());
        fs::write(&path, b"broken").await.unwrap();
        assert!(store.remove_many(&ids).await.is_err());
        assert_eq!(fs::read(&path).await.unwrap(), b"broken");
    }

    #[tokio::test]
    #[ignore = "explicit local queue I/O measurement"]
    async fn measure_progress_batch_and_delta_payload() {
        for count in [50, 200, 500] {
            let directory = tempfile::tempdir().unwrap();
            let single = TaskStore::new(directory.path().join("single.json"));
            let batch = TaskStore::new(directory.path().join("batch.json"));
            let tasks = (0..count)
                .map(|index| {
                    let mut task = DownloadTask::from_request(DownloadRequest::new(
                        format!("https://example.test/{index}.bin"),
                        directory.path(),
                    ));
                    task.state = DownloadState::Running;
                    task
                })
                .collect::<Vec<_>>();
            single.upsert_many(tasks.clone()).await.unwrap();
            batch.upsert_many(tasks.clone()).await.unwrap();
            let updates = tasks
                .iter()
                .take(10)
                .map(|task| ProgressUpdate {
                    id: task.id.clone(),
                    downloaded: 42,
                    total: Some(100),
                    speed: 7,
                    cancel: crate::CancelToken::default(),
                })
                .collect::<Vec<_>>();
            let start = std::time::Instant::now();
            for _ in 0..4 {
                for update in &updates {
                    single
                        .apply_progress_batch(std::slice::from_ref(update))
                        .await
                        .unwrap();
                }
            }
            let sequential = start.elapsed().as_micros();
            let mut cache = crate::QueueSnapshotCache::default();
            let initial = batch.delta(None, &mut cache).await.unwrap();
            let start = std::time::Instant::now();
            for _ in 0..4 {
                batch.apply_progress_batch(&updates).await.unwrap();
            }
            let combined = start.elapsed().as_micros();
            let delta = batch
                .delta(Some(&initial.cursor), &mut cache)
                .await
                .unwrap();
            let changed = serde_json::to_vec(&delta).unwrap().len();
            let full = serde_json::to_vec(&batch.list().await.unwrap())
                .unwrap()
                .len();
            assert_eq!(delta.changed.len(), 10);
            println!(
                "QUEUE_MEASURE tasks={count} active=10 rounds=4 sequential_us={sequential} batch_us={combined} full_bytes={full} changed_bytes={changed}"
            );
        }
    }
}
