use super::*;
use crate::{DownloadState, QueueRunner, QueueRunnerOptions, TaskStore};
use tokio::net::TcpListener;

async fn serve(
    handler: impl Fn(&str) -> String + Send + Sync + 'static,
) -> (String, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}", listener.local_addr().unwrap());
    let handler = Arc::new(handler);
    let run = tokio::spawn(async move {
        loop {
            let (mut socket, _) = listener.accept().await.unwrap();
            let handler = handler.clone();
            tokio::spawn(async move {
                let mut buffer = [0; 8192];
                let size = socket.read(&mut buffer).await.unwrap();
                let reply = handler(&String::from_utf8_lossy(&buffer[..size]));
                let _ = socket.write_all(reply.as_bytes()).await;
            });
        }
    });
    (source, run)
}

fn response(status: &str, headers: &str, body: &str) -> String {
    format!(
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\n{headers}Connection: close\r\n\r\n{body}",
        body.len()
    )
}

async fn seed(dir: &Path, source: &str, bytes: &[u8]) {
    fs::write(dir.join("file.bin"), bytes).await.unwrap();
    let saved = HttpCheckpoint {
        source_hash: sha256_bytes(source.as_bytes()),
        final_url_hash: sha256_bytes(source.as_bytes()),
        validator: Some(HttpValidator {
            kind: "etag".into(),
            value: "\"v1\"".into(),
        }),
        total: Some(4),
        bytes: bytes.len() as u64,
        sha256: sha256_bytes(bytes),
    };
    fs::write(
        http_resume_path(&dir.join("file.bin")),
        serde_json::to_vec(&saved).unwrap(),
    )
    .await
    .unwrap();
}

#[tokio::test]
async fn resume_accepts_only_matching_entity_range_and_local_digest() {
    for case in [
        "resume",
        "changed",
        "bad-start",
        "bad-etag",
        "tampered",
        "untracked",
        "other-source",
    ] {
        let (base, server) = serve(move |request| {
            let range = request.to_ascii_lowercase().contains("range: bytes=2-");
            if matches!(case, "tampered" | "untracked" | "other-source") {
                assert!(!range);
                return response("200 OK", "ETag: \"v2\"\r\n", "NEW!");
            }
            assert!(range);
            assert!(request.to_ascii_lowercase().contains("if-range: \"v1\""));
            match case {
                "changed" => response("200 OK", "ETag: \"v2\"\r\n", "NEW!"),
                "bad-start" => response(
                    "206 Partial Content",
                    "ETag: \"v1\"\r\nContent-Range: bytes 0-1/4\r\n",
                    "NE",
                ),
                "bad-etag" => response(
                    "206 Partial Content",
                    "ETag: \"v2\"\r\nContent-Range: bytes 2-3/4\r\n",
                    "W!",
                ),
                _ => response(
                    "206 Partial Content",
                    "ETag: \"v1\"\r\nContent-Range: bytes 2-3/4\r\n",
                    "W!",
                ),
            }
        })
        .await;
        let dir = tempfile::tempdir().unwrap();
        let source = format!("{base}/file.bin");
        seed(
            dir.path(),
            if case == "other-source" {
                "https://other.test/file.bin"
            } else {
                &source
            },
            b"NE",
        )
        .await;
        if case == "tampered" {
            fs::write(dir.path().join("file.bin"), b"OL").await.unwrap();
        }
        if case == "untracked" {
            fs::remove_file(http_resume_path(&dir.path().join("file.bin")))
                .await
                .unwrap();
        }
        let result = DownloadEngine::new()
            .download_with_options(
                DownloadRequest::new(source, dir.path()),
                DownloadOptions::new(1, None),
            )
            .await;
        if matches!(case, "bad-start" | "bad-etag") {
            assert!(
                matches!(result, Err(DownloadError::HttpRange(_))),
                "{case}: {result:?}"
            );
            assert_eq!(fs::read(dir.path().join("file.bin")).await.unwrap(), b"NE");
        } else {
            let result = result.unwrap();
            assert_eq!(result.resumed_from, if case == "resume" { 2 } else { 0 });
            assert_eq!(fs::read(result.output_path).await.unwrap(), b"NEW!");
        }
        server.abort();
    }
}

#[tokio::test]
async fn equal_length_416_requires_current_validator_and_local_integrity() {
    for matches in [false, true] {
        let (base, server) = serve(move |request| {
            if request.to_ascii_lowercase().contains("range: bytes=4-") {
                response(
                    "416 Range Not Satisfiable",
                    if matches {
                        "ETag: \"v1\"\r\nContent-Range: bytes */4\r\n"
                    } else {
                        "ETag: \"v2\"\r\nContent-Range: bytes */4\r\n"
                    },
                    "",
                )
            } else {
                response("200 OK", "ETag: \"v2\"\r\n", "NEW!")
            }
        })
        .await;
        let dir = tempfile::tempdir().unwrap();
        let source = format!("{base}/file.bin");
        seed(dir.path(), &source, b"OLD!").await;
        let result = DownloadEngine::new()
            .download_with_options(
                DownloadRequest::new(source, dir.path()),
                DownloadOptions::new(1, None),
            )
            .await
            .unwrap();
        assert_eq!(result.resumed_from, if matches { 4 } else { 0 });
        assert_eq!(
            fs::read(result.output_path).await.unwrap(),
            if matches { b"OLD!" } else { b"NEW!" }
        );
        server.abort();
    }
}

#[tokio::test]
async fn pause_interrupts_http_headers_body_and_parallel_ranges() {
    for (body, threads) in [(false, 1), (true, 1), (false, 4), (true, 4)] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let source = format!("http://{}/file.bin", listener.local_addr().unwrap());
        let (ready, waiting) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let mut ready = Some(ready);
            loop {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut buffer = [0; 2048];
                let size = socket.read(&mut buffer).await.unwrap();
                let request = String::from_utf8_lossy(&buffer[..size]);
                if request.starts_with("HEAD") {
                    socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 16\r\nETag: \"v1\"\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n").await.unwrap();
                    continue;
                }
                if body {
                    let header = if threads == 1 {
                        "HTTP/1.1 200 OK\r\nContent-Length: 16\r\nETag: \"v1\"\r\n\r\nX"
                    } else {
                        "HTTP/1.1 206 Partial Content\r\nContent-Length: 4\r\nETag: \"v1\"\r\nContent-Range: bytes 0-3/16\r\n\r\nX"
                    };
                    socket.write_all(header.as_bytes()).await.unwrap();
                }
                ready.take().unwrap().send(()).unwrap();
                std::future::pending::<()>().await;
            }
        });
        let dir = tempfile::tempdir().unwrap();
        let request = DownloadRequest::new(source, dir.path());
        let cancel = CancelToken::default();
        let signal = cancel.clone();
        let run = tokio::spawn(async move {
            DownloadEngine::new()
                .download_with_control_and_options(
                    request,
                    None,
                    Some(signal),
                    DownloadOptions::new(threads, None),
                )
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), waiting)
            .await
            .unwrap()
            .unwrap();
        cancel.cancel();
        assert!(matches!(
            tokio::time::timeout(Duration::from_secs(1), run)
                .await
                .unwrap()
                .unwrap(),
            Err(DownloadError::Paused)
        ));
        server.abort();
    }
}

#[tokio::test]
async fn distinct_tasks_cannot_overwrite_the_same_output_even_after_completion() {
    let (base, server) = serve(|request| {
        response(
            "200 OK",
            "",
            if request.contains("/a ") {
                "AAAA"
            } else {
                "BBBB"
            },
        )
    })
    .await;
    let dir = tempfile::tempdir().unwrap();
    let store = TaskStore::new(dir.path().join("queue.json"));
    for name in ["a", "b"] {
        let mut request = DownloadRequest::new(format!("{base}/{name}"), dir.path());
        request.file_name = Some("same.bin".into());
        store.enqueue(request).await.unwrap();
    }
    let report = QueueRunner::new(store.clone())
        .run_queued_with_options(
            2,
            QueueRunnerOptions {
                download: DownloadOptions::new(1, None),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!((report.finished, report.failed), (1, 1));
    let before = fs::read(dir.path().join("same.bin")).await.unwrap();
    let failed = report
        .tasks
        .iter()
        .find(|task| task.state == DownloadState::Failed)
        .unwrap();
    let result = QueueRunner::new(store)
        .run_task_with_options(
            &failed.id,
            QueueRunnerOptions {
                restart_existing: true,
                download: DownloadOptions::new(1, None),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(result.task.state, DownloadState::Failed);
    assert_eq!(fs::read(dir.path().join("same.bin")).await.unwrap(), before);
    server.abort();
}

#[tokio::test]
async fn redirected_master_and_media_resolve_resources_at_final_urls() {
    let (base, server) = serve(|request| {
        let path = request.split_whitespace().nth(1).unwrap();
        match path {
            "/entry.m3u8" => response("302 Found", "Location: /cdn/master.m3u8\r\n", ""),
            "/cdn/master.m3u8" => response(
                "200 OK",
                "",
                "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nvariant.m3u8\n",
            ),
            "/cdn/variant.m3u8" => response("302 Found", "Location: /media/list.m3u8\r\n", ""),
            "/media/list.m3u8" => response(
                "200 OK",
                "",
                "#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:1,\nseg.m4s\n#EXT-X-ENDLIST\n",
            ),
            "/media/init.mp4" => response("200 OK", "", "0000ftypINIT"),
            "/media/seg.m4s" => response("200 OK", "", "SEGMENT"),
            _ => response("404 Not Found", "", ""),
        }
    })
    .await;
    let dir = tempfile::tempdir().unwrap();
    let result = DownloadEngine::new()
        .download(DownloadRequest::new(
            format!("{base}/entry.m3u8"),
            dir.path(),
        ))
        .await
        .unwrap();
    assert_eq!(
        fs::read(result.output_path).await.unwrap(),
        b"0000ftypINITSEGMENT"
    );
    assert!(dir.path().join("entry.mp4").exists());
    server.abort();
}

#[tokio::test]
async fn multiple_hls_initialization_sections_fail_without_publishing_output() {
    let (base, server) = serve(|_| response("200 OK", "", "#EXTM3U\n#EXT-X-MAP:URI=\"one.mp4\"\n#EXTINF:1,\none.m4s\n#EXT-X-DISCONTINUITY\n#EXT-X-MAP:URI=\"two.mp4\"\n#EXTINF:1,\ntwo.m4s\n#EXT-X-ENDLIST\n")).await;
    let dir = tempfile::tempdir().unwrap();
    let result = DownloadEngine::new()
        .download(DownloadRequest::new(
            format!("{base}/list.m3u8"),
            dir.path(),
        ))
        .await;
    assert!(matches!(result, Err(DownloadError::UnsupportedHlsMap)));
    assert!(!dir.path().join("list.mp4").exists());
    server.abort();
}

#[tokio::test]
async fn native_allowlist_preserves_ineligible_sftp_tasks() {
    let (base, server) = serve(|_| response("200 OK", "", "ok")).await;
    let dir = tempfile::tempdir().unwrap();
    let store = TaskStore::new(dir.path().join("queue.json"));
    let private = store
        .enqueue(DownloadRequest::new(
            "sftp://127.0.0.1:1/private.bin",
            dir.path(),
        ))
        .await
        .unwrap();
    let http = store
        .enqueue(DownloadRequest::new(format!("{base}/http.bin"), dir.path()))
        .await
        .unwrap();
    let report = QueueRunner::new(store.clone())
        .run_queued_with_options(
            2,
            QueueRunnerOptions {
                task_ids: Some([http.id.clone()].into_iter().collect()),
                download: DownloadOptions::new(1, None),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(report.finished, 1);
    assert_eq!(report.total_queued, 1);
    assert_eq!(
        store.get(&private.id).await.unwrap().state,
        DownloadState::Queued
    );
    server.abort();
}

#[tokio::test]
async fn redownload_waits_for_capacity_then_clears_old_content() {
    let (base, server) = serve(|request| {
        assert!(!request.to_ascii_lowercase().contains("range:"));
        response("200 OK", "", "NEW!")
    })
    .await;
    let dir = tempfile::tempdir().unwrap();
    let store = TaskStore::new(dir.path().join("queue.json"));
    let active = store
        .enqueue(DownloadRequest::new(
            format!("{base}/active.bin"),
            dir.path(),
        ))
        .await
        .unwrap();
    store
        .set_state(&active.id, DownloadState::Running)
        .await
        .unwrap();
    let done = store
        .enqueue(DownloadRequest::new(format!("{base}/file.bin"), dir.path()))
        .await
        .unwrap();
    store
        .set_state(&done.id, DownloadState::Finished)
        .await
        .unwrap();
    fs::write(dir.path().join("file.bin"), b"OLD!")
        .await
        .unwrap();
    let result = QueueRunner::new(store.clone())
        .run_task_with_options(
            &done.id,
            QueueRunnerOptions {
                concurrency: Some(1),
                restart_existing: true,
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(result.task.state, DownloadState::Queued);
    assert!(result.task.restart_pending);
    assert_eq!(
        fs::read(dir.path().join("file.bin")).await.unwrap(),
        b"OLD!"
    );
    store
        .set_state(&active.id, DownloadState::Paused)
        .await
        .unwrap();
    let report = QueueRunner::new(store)
        .run_queued_with_options(
            1,
            QueueRunnerOptions {
                download: DownloadOptions::new(1, None),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(report.finished, 1);
    assert_eq!(
        fs::read(dir.path().join("file.bin")).await.unwrap(),
        b"NEW!"
    );
    server.abort();
}

#[tokio::test]
async fn redirected_resume_restarts_when_different_resources_share_an_etag() {
    let (base, server) = serve(|request| {
        if request.contains("/entry.bin ") {
            response("302 Found", "Location: /v2.bin\r\n", "")
        } else if request.to_ascii_lowercase().contains("range:") {
            response(
                "206 Partial Content",
                "ETag: \"v1\"\r\nContent-Range: bytes 2-3/4\r\n",
                "W!",
            )
        } else {
            response("200 OK", "ETag: \"v1\"\r\n", "NEW!")
        }
    })
    .await;
    let dir = tempfile::tempdir().unwrap();
    let source = format!("{base}/entry.bin");
    seed(dir.path(), &source, b"OL").await;
    let path = http_resume_path(&dir.path().join("file.bin"));
    let mut saved: HttpCheckpoint =
        serde_json::from_slice(&fs::read(&path).await.unwrap()).unwrap();
    saved.final_url_hash = sha256_bytes(format!("{base}/v1.bin").as_bytes());
    fs::write(&path, serde_json::to_vec(&saved).unwrap())
        .await
        .unwrap();
    let mut request = DownloadRequest::new(source, dir.path());
    request.file_name = Some("file.bin".into());
    let result = DownloadEngine::new()
        .download_with_options(request, DownloadOptions::new(1, None))
        .await
        .unwrap();
    assert_eq!(result.resumed_from, 0);
    assert_eq!(fs::read(result.output_path).await.unwrap(), b"NEW!");
    server.abort();
}

#[tokio::test]
async fn resume_discards_uncheckpointed_tail_after_process_interruption() {
    let (base, server) = serve(|request| {
        assert!(request.to_ascii_lowercase().contains("range: bytes=2-"));
        response(
            "206 Partial Content",
            "ETag: \"v1\"\r\nContent-Range: bytes 2-3/4\r\n",
            "W!",
        )
    })
    .await;
    let dir = tempfile::tempdir().unwrap();
    let source = format!("{base}/file.bin");
    seed(dir.path(), &source, b"NE").await;
    fs::write(dir.path().join("file.bin"), b"NEuncheckpointed")
        .await
        .unwrap();
    let result = DownloadEngine::new()
        .download_with_options(
            DownloadRequest::new(source, dir.path()),
            DownloadOptions::new(1, None),
        )
        .await
        .unwrap();
    assert_eq!(result.resumed_from, 2);
    assert_eq!(fs::read(result.output_path).await.unwrap(), b"NEW!");
    server.abort();
}

#[tokio::test]
async fn torrent_metadata_reserves_the_actual_multifile_output_directory() {
    let (base, server) = serve(|_| response("200 OK", "", "KEEP")).await;
    for multifile in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let output = if multifile {
            dir.path().join("bundle")
        } else {
            dir.path().to_path_buf()
        };
        DownloadEngine::new()
            .download_with_options(
                DownloadRequest::new(format!("{base}/file.bin"), &output),
                DownloadOptions::new(1, None),
            )
            .await
            .unwrap();
        let mut torrent = if multifile {
            b"d4:infod5:filesld6:lengthi4e4:pathl8:file.bineed6:lengthi0e4:pathl9:empty.bineee4:name6:bundle12:piece lengthi4e6:pieces20:".to_vec()
        } else {
            b"d4:infod6:lengthi4e4:name8:file.bin12:piece lengthi4e6:pieces20:".to_vec()
        };
        torrent.extend([0; 20]);
        torrent.extend(b"ee");
        let source = dir.path().join("source.torrent");
        fs::write(&source, torrent).await.unwrap();
        let result = tokio::time::timeout(
            Duration::from_secs(5),
            DownloadEngine::new()
                .download(DownloadRequest::new(source.to_string_lossy(), dir.path())),
        )
        .await
        .unwrap();
        assert!(
            matches!(result, Err(DownloadError::OutputConflict(_))),
            "{result:?}"
        );
        assert_eq!(fs::read(output.join("file.bin")).await.unwrap(), b"KEEP");
    }
    server.abort();
}
