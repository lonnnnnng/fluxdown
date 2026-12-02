use anyhow::Result;
use fluxdown_core::{QueueSnapshotCache, TaskStore};
use std::io::Write;
use std::time::Duration;

pub async fn run(store: TaskStore, interval_ms: u64, count: Option<u64>) -> Result<()> {
    let mut cache = QueueSnapshotCache::default();
    let mut cursor: Option<String> = None;
    let mut sequence = 0;
    let mut polls = 0;
    loop {
        let delta = store.delta(cursor.as_deref(), &mut cache).await?;
        cursor = Some(delta.cursor.clone());
        let changed = delta
            .changed
            .into_iter()
            .map(|task| task.redacted_for_display())
            .collect::<Vec<_>>();
        if delta.reset || !changed.is_empty() || !delta.removed.is_empty() || delta.order.is_some()
        {
            sequence += 1;
            // 作者: long。每行独立 JSON，显式携带重置/删除/顺序；来源和错误先脱敏，不能向日志泄露密码。
            let event = serde_json::json!({"event":if delta.reset {"snapshot"} else {"delta"},"sequence":sequence,"cursor":delta.cursor,"tasks":changed,"removed":delta.removed,"order":delta.order});
            let mut stdout = std::io::stdout().lock();
            serde_json::to_writer(&mut stdout, &event)?;
            writeln!(stdout)?;
            stdout.flush()?;
        }
        polls += 1;
        if count.is_some_and(|count| polls >= count) {
            return Ok(());
        }
        // 作者: long。CLI 由终端信号直接结束；有限轮数供脚本和测试在受控时间内退出。
        tokio::time::sleep(Duration::from_millis(interval_ms.clamp(100, 60_000))).await;
    }
}
