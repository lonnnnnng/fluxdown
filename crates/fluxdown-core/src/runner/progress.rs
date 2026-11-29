use crate::{TaskStore, TaskStoreError, store::ProgressUpdate};
use std::{sync::Arc, time::Duration};
use tokio::sync::{mpsc, oneshot};

struct PendingProgress {
    update: ProgressUpdate,
    reply: oneshot::Sender<Result<bool, Arc<str>>>,
}

pub(super) struct ProgressWriter {
    sender: mpsc::Sender<PendingProgress>,
}

impl ProgressWriter {
    pub fn start(store: TaskStore) -> Arc<Self> {
        static WRITERS: std::sync::OnceLock<
            std::sync::Mutex<
                std::collections::HashMap<std::path::PathBuf, std::sync::Weak<ProgressWriter>>,
            >,
        > = std::sync::OnceLock::new();
        let mut writers = WRITERS.get_or_init(Default::default).lock().unwrap();
        writers.retain(|_, writer| writer.strong_count() > 0);
        if let Some(writer) = writers.get(store.path()).and_then(std::sync::Weak::upgrade) {
            return writer;
        }
        let path = store.path().to_owned();
        let (sender, mut receiver) = mpsc::channel::<PendingProgress>(64);
        tokio::spawn(async move {
            while let Some(first) = receiver.recv().await {
                // 作者: long。同一运行器的各任务共用一个落盘窗口；每任务等待确认期间 watch 仅保留最新进度。
                tokio::time::sleep(Duration::from_millis(250)).await;
                let mut pending = vec![first];
                while let Ok(item) = receiver.try_recv() {
                    pending.push(item);
                }
                pending.retain(|item| !item.reply.is_closed());
                if pending.is_empty() {
                    continue;
                }
                let (updates, replies): (Vec<_>, Vec<_>) = pending
                    .into_iter()
                    .map(|item| (item.update, item.reply))
                    .unzip();
                match store.apply_progress_batch(&updates).await {
                    Ok(applied) => {
                        for (reply, applied) in replies.into_iter().zip(applied) {
                            let _ = reply.send(Ok(applied));
                        }
                    }
                    Err(error) => {
                        let error: Arc<str> = error.to_string().into();
                        for reply in replies {
                            let _ = reply.send(Err(error.clone()));
                        }
                    }
                }
            }
        });
        let writer = Arc::new(Self { sender });
        writers.insert(path, Arc::downgrade(&writer));
        writer
    }

    pub async fn submit(&self, update: ProgressUpdate) -> Result<bool, TaskStoreError> {
        let (reply, result) = oneshot::channel();
        self.sender
            .send(PendingProgress { update, reply })
            .await
            .map_err(|_| std::io::Error::other("进度写入器已停止"))?;
        result
            .await
            .map_err(|_| std::io::Error::other("进度写入器未确认写入"))?
            .map_err(|error| std::io::Error::other(error.to_string()).into())
    }
}

// 作者: long。最后一个 sender 关闭后 worker 自行退出；不能 abort 在途 spawn_blocking 写盘，
// 否则事务锁提前释放而旧文件仍可能迟到覆盖暂停、删除或完成状态。
