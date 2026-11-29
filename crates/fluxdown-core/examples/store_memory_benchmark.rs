use fluxdown_core::{DownloadRequest, DownloadTask, TaskStore, TorrentFileMetadata};
use std::io::{BufWriter, Write};
use std::time::Instant;

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let args = std::env::args().collect::<Vec<_>>();
    anyhow::ensure!(
        args.len() == 3,
        "usage: store_memory_benchmark prepare|full|light QUEUE_PATH"
    );
    let mode = &args[1];
    let path = std::path::Path::new(&args[2]);
    if mode == "prepare" {
        // 作者: long。准备与测量分进程，避免夹具生成的堆分配污染读取峰值；拒绝覆盖已有队列。
        let file = std::fs::File::create_new(path)?;
        let mut writer = BufWriter::new(file);
        writer.write_all(b"{\"tasks\":[")?;
        for index in 0..100 {
            if index != 0 {
                writer.write_all(b",")?;
            }
            let mut request =
                DownloadRequest::new("https://example.test/bundle.torrent", "/unused");
            request.task_id = Some(index.to_string());
            request.torrent_files = (0..1000)
                .map(|file| TorrentFileMetadata {
                    index: file,
                    path: format!("bundle-{index}/chapter-{file}/video.mp4"),
                    name: "video.mp4".into(),
                    size: 1024,
                    is_streamable: true,
                })
                .collect();
            serde_json::to_writer(&mut writer, &DownloadTask::from_request(request))?;
        }
        writer.write_all(b"]}")?;
        writer.flush()?;
        println!(
            "{}",
            serde_json::json!({"queue_bytes": std::fs::metadata(path)?.len()})
        );
        return Ok(());
    }
    anyhow::ensure!(mode == "full" || mode == "light", "invalid mode");
    let store = TaskStore::new(path);
    let started = Instant::now();
    for _ in 0..30 {
        let count = if mode == "full" {
            std::hint::black_box(store.list().await?).len()
        } else {
            std::hint::black_box(store.scheduling_snapshot().await?).len()
        };
        anyhow::ensure!(count == 100, "expected 100 tasks");
    }
    println!(
        "{}",
        serde_json::json!({"mode": mode, "iterations": 30, "seconds": started.elapsed().as_secs_f64()})
    );
    Ok(())
}
