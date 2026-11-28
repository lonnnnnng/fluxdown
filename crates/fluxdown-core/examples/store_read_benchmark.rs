use fluxdown_core::{DownloadRequest, DownloadTask, TaskStore};
use std::time::Instant;

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    // 作者: long。隔离队列与真实下载目录，前后版本用相同规模和读取次数比较解析开销。
    for count in [1_000, 10_000] {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("queue.json");
        let tasks = (0..count)
            .map(|index| {
                let mut request =
                    DownloadRequest::new(format!("https://example.test/{index}.bin"), dir.path());
                request.task_id = Some(index.to_string());
                DownloadTask::from_request(request)
            })
            .collect::<Vec<_>>();
        let bytes = serde_json::to_vec(&serde_json::json!({"tasks": tasks}))?;
        std::fs::write(&path, &bytes)?;
        let store = TaskStore::new(&path);
        let start = Instant::now();
        store.get("500").await?;
        let cold = start.elapsed();
        let start = Instant::now();
        for _ in 0..100 {
            TaskStore::new(&path).get("500").await?;
        }
        let get = start.elapsed();
        let start = Instant::now();
        for _ in 0..20 {
            store.list().await?;
        }
        println!(
            "tasks={count} bytes={} cold_ms={:.2} get100_ms={:.2} list20_ms={:.2}",
            bytes.len(),
            cold.as_secs_f64() * 1000.0,
            get.as_secs_f64() * 1000.0,
            start.elapsed().as_secs_f64() * 1000.0
        );
    }
    Ok(())
}
