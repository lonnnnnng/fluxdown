use fluxdown_core::DownloadTask;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::{self, Write};

struct FingerprintWriter(Sha256);

impl Write for FingerprintWriter {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0.update(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[derive(Default)]
pub(crate) struct QueueSnapshotCache {
    cursor: Option<String>,
    fingerprints: HashMap<String, [u8; 32]>,
    order: Vec<String>,
}

#[derive(Serialize)]
pub(crate) struct QueueDelta {
    pub base_cursor: Option<String>,
    pub cursor: String,
    pub reset: bool,
    pub changed: Vec<DownloadTask>,
    pub removed: Vec<String>,
    pub order: Option<Vec<String>>,
}

impl QueueSnapshotCache {
    pub fn diff(
        &mut self,
        base: Option<&str>,
        tasks: Vec<DownloadTask>,
    ) -> Result<QueueDelta, serde_json::Error> {
        let reset = base.is_none() || base != self.cursor.as_deref();
        let mut fingerprints = HashMap::with_capacity(tasks.len());
        let mut order = Vec::with_capacity(tasks.len());
        let mut changed = Vec::new();
        let mut digest = Sha256::new();
        for task in tasks {
            // 作者: long。恢复备份或外部编辑可能保留旧 revision；对完整记录取指纹，不能漏掉同版本内容变化。
            // 作者: long。序列化直接进入摘要，避免每次刷新为大型文件清单分配完整 JSON 字节副本。
            let mut writer = FingerprintWriter(Sha256::new());
            serde_json::to_writer(&mut writer, &task)?;
            let fingerprint: [u8; 32] = writer.0.finalize().into();
            digest.update(fingerprint);
            order.push(task.id.clone());
            fingerprints.insert(task.id.clone(), fingerprint);
            if reset || self.fingerprints.get(&task.id) != Some(&fingerprint) {
                changed.push(task);
            }
        }
        let removed = if reset {
            Vec::new()
        } else {
            self.order
                .iter()
                .filter(|id| !fingerprints.contains_key(*id))
                .cloned()
                .collect()
        };
        let cursor = format!("{:x}", digest.finalize());
        let response_order = (reset || order != self.order).then(|| order.clone());
        self.cursor = Some(cursor.clone());
        self.fingerprints = fingerprints;
        self.order = order;
        Ok(QueueDelta {
            base_cursor: base.map(str::to_owned),
            cursor,
            reset,
            changed,
            removed,
            order: response_order,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fluxdown_core::{DownloadRequest, DownloadState};

    fn task(id: &str) -> DownloadTask {
        let mut request = DownloadRequest::new(format!("https://example.test/{id}"), "/tmp");
        request.task_id = Some(id.into());
        DownloadTask::from_request(request)
    }

    #[test]
    fn unchanged_snapshot_is_small_and_single_change_preserves_order() {
        let mut tasks = (0..1000).map(|i| task(&i.to_string())).collect::<Vec<_>>();
        let full_bytes = serde_json::to_vec(&tasks).unwrap().len();
        let mut cache = QueueSnapshotCache::default();
        let first = cache.diff(None, tasks.clone()).unwrap();
        assert!(first.reset);
        let same = cache.diff(Some(&first.cursor), tasks.clone()).unwrap();
        assert!(!same.reset);
        assert!(same.changed.is_empty() && same.removed.is_empty() && same.order.is_none());
        assert!(serde_json::to_vec(&same).unwrap().len() < 300);
        tasks[500].set_progress(512, Some(1024));
        let delta = cache.diff(Some(&same.cursor), tasks).unwrap();
        assert_eq!(delta.changed.len(), 1);
        assert_eq!(delta.changed[0].id, "500");
        assert!(delta.order.is_none());
        let delta_bytes = serde_json::to_vec(&delta).unwrap().len();
        assert!(delta_bytes * 100 < full_bytes);
        eprintln!("1000 tasks full={full_bytes} bytes; single-task delta={delta_bytes} bytes");
    }

    #[test]
    fn deletion_reorder_restore_and_stale_cursor_are_reconciled() {
        let mut cache = QueueSnapshotCache::default();
        let a = task("a");
        let b = task("b");
        let first = cache.diff(None, vec![a.clone(), b.clone()]).unwrap();
        let reordered = cache
            .diff(Some(&first.cursor), vec![b.clone(), a.clone()])
            .unwrap();
        assert_eq!(reordered.order.unwrap(), ["b", "a"]);
        assert!(reordered.changed.is_empty());
        let mut restored = a.clone();
        restored.state = DownloadState::Finished;
        let changed = cache
            .diff(Some(&reordered.cursor), vec![restored.clone()])
            .unwrap();
        assert_eq!(changed.removed, ["b"]);
        assert_eq!(changed.changed[0].state, DownloadState::Finished);
        let stale = cache.diff(Some(&first.cursor), vec![restored]).unwrap();
        assert!(stale.reset);
        assert_eq!(stale.changed.len(), 1);
        let empty = cache.diff(Some(&stale.cursor), Vec::new()).unwrap();
        assert_eq!(empty.removed, ["a"]);
        assert_eq!(empty.order, Some(Vec::new()));
        let restarted = QueueSnapshotCache::default()
            .diff(Some(&empty.cursor), vec![a])
            .unwrap();
        assert!(restarted.reset);
    }
}
