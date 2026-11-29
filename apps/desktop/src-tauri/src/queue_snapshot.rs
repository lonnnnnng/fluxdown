#[cfg(test)]
use fluxdown_core::DownloadTask;
pub(crate) use fluxdown_core::{QueueDelta, QueueSnapshotCache};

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
