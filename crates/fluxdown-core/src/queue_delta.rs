use crate::DownloadTask;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    io::{self, Write},
};

struct HashWriter(Sha256);
impl Write for HashWriter {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0.update(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{DownloadRequest, TaskStore};

    #[tokio::test]
    async fn store_delta_preserves_same_revision_edits_deletion_and_reset() {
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
        let mut cache = QueueSnapshotCache::default();
        let first = store.delta(None, &mut cache).await.unwrap();
        assert!(first.reset);
        let same = store.delta(Some(&first.cursor), &mut cache).await.unwrap();
        assert!(same.changed.is_empty() && same.removed.is_empty() && same.order.is_none());
        let raw = std::fs::read_to_string(&path).unwrap();
        std::fs::write(&path, raw.replace("example.test/old", "example.test/new")).unwrap();
        let edited = store.delta(Some(&same.cursor), &mut cache).await.unwrap();
        assert_eq!(edited.changed.len(), 1);
        assert_eq!(edited.changed[0].revision, task.revision);
        store.remove(&task.id).await.unwrap();
        let deleted = store.delta(Some(&edited.cursor), &mut cache).await.unwrap();
        assert_eq!(deleted.removed, [task.id]);
        let reset = store.delta(Some("stale"), &mut cache).await.unwrap();
        assert!(reset.reset && reset.changed.is_empty());
        std::fs::write(&path, "broken").unwrap();
        assert!(store.delta(Some(&reset.cursor), &mut cache).await.is_err());
    }
}

#[derive(Default)]
pub struct QueueSnapshotCache {
    cursor: Option<String>,
    source_cursor: Option<String>,
    fingerprints: HashMap<String, [u8; 32]>,
    order: Vec<String>,
}

#[derive(Serialize)]
pub struct QueueDelta {
    pub base_cursor: Option<String>,
    pub cursor: String,
    pub reset: bool,
    pub changed: Vec<DownloadTask>,
    pub removed: Vec<String>,
    pub order: Option<Vec<String>>,
}

impl QueueSnapshotCache {
    pub(crate) fn unchanged(&self, base: Option<&str>, source: Option<&str>) -> Option<QueueDelta> {
        if base.is_none()
            || base != self.cursor.as_deref()
            || source.is_none()
            || source != self.source_cursor.as_deref()
        {
            return None;
        }
        Some(QueueDelta {
            base_cursor: self.cursor.clone(),
            cursor: self.cursor.clone()?,
            reset: false,
            changed: Vec::new(),
            removed: Vec::new(),
            order: None,
        })
    }

    pub fn diff(
        &mut self,
        base: Option<&str>,
        tasks: impl AsRef<[DownloadTask]>,
    ) -> Result<QueueDelta, serde_json::Error> {
        self.diff_snapshot(base, tasks.as_ref(), None)
    }

    pub(crate) fn diff_snapshot(
        &mut self,
        base: Option<&str>,
        tasks: &[DownloadTask],
        source_cursor: Option<&str>,
    ) -> Result<QueueDelta, serde_json::Error> {
        let reset = base.is_none() || base != self.cursor.as_deref();
        // 作者: long。store 已逐字核对磁盘内容；同快照无需再次序列化所有 Torrent 清单，但过期游标仍要全量恢复。
        if let Some(delta) = self.unchanged(base, source_cursor) {
            return Ok(delta);
        }
        let mut fingerprints = HashMap::with_capacity(tasks.len());
        let mut order = Vec::with_capacity(tasks.len());
        let mut changed = Vec::new();
        let mut digest = Sha256::new();
        for task in tasks {
            // 作者: long。外部恢复可能保留 revision；完整内容指纹避免漏掉同版本内容变化。
            let mut writer = HashWriter(Sha256::new());
            serde_json::to_writer(&mut writer, task)?;
            let fingerprint: [u8; 32] = writer.0.finalize().into();
            digest.update(fingerprint);
            order.push(task.id.clone());
            fingerprints.insert(task.id.clone(), fingerprint);
            if reset || self.fingerprints.get(&task.id) != Some(&fingerprint) {
                changed.push(task.clone());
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
        self.source_cursor = source_cursor.map(str::to_owned);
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
