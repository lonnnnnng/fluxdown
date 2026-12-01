use super::*;
use crate::{DownloadState, QueueRunner, QueueRunnerOptions, TaskStore};
use tokio::net::TcpListener;

#[tokio::test]
async fn edited_link_never_splices_old_content_and_retains_cleanup_ownership() {
    let (base, server) = serve(|request| {
        assert!(!request.to_ascii_lowercase().contains("range:"));
        response("200 OK", "ETag: \"new\"\r\n", "NEW!")
    })
    .await;
    let dir = tempfile::tempdir().unwrap();
    let store = TaskStore::new(dir.path().join("queue.json"));
    let original = format!("{base}/expired.bin");
    let mut request = DownloadRequest::new(&original, dir.path());
    request.file_name = Some("file.bin".into());
    let task = store.enqueue(request).await.unwrap();
    seed(dir.path(), &original, b"OL").await;
    fs::write(
        dir.path().join(".file.bin.fluxdown-owner"),
        sha256_bytes(format!("{}\n{}", task.id, original)),
    )
    .await
    .unwrap();
    store
        .set_state(&task.id, DownloadState::Running)
        .await
        .unwrap();
    let task = store
        .set_state(&task.id, DownloadState::Paused)
        .await
        .unwrap();
    let edited = store
        .edit_task(crate::TaskEdit {
            id: task.id.clone(),
            revision: task.revision,
            source: format!("{base}/renewed.bin"),
            file_name: "file.bin".into(),
            output_dir: dir.path().to_path_buf(),
            scheduled_at_ms: None,
        })
        .await
        .unwrap();
    let report = QueueRunner::new(store.clone())
        .run_task_with_options(
            &task.id,
            QueueRunnerOptions {
                retry_attempts: 0,
                download: DownloadOptions::new(1, None),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(
        report.task.state,
        DownloadState::Finished,
        "{:?}",
        report.task.error
    );
    assert_eq!(
        fs::read(dir.path().join("file.bin")).await.unwrap(),
        b"NEW!"
    );
    assert_eq!(report.task.output_owner, edited.output_owner);
    assert!(
        store.task_storage(&task.id, false, None).await.unwrap()["files"]
            .as_array()
            .unwrap()
            .iter()
            .any(|file| file["bytes"] == 4)
    );
    server.abort();
}

#[tokio::test]
async fn scheduled_queue_runs_only_due_tasks_and_manual_pause_survives() {
    let (base, server) = serve(|_| response("200 OK", "", "scheduled")).await;
    let dir = tempfile::tempdir().unwrap();
    let store = TaskStore::new(dir.path().join("queue.json"));
    let mut request = DownloadRequest::new(format!("{base}/scheduled.bin"), dir.path());
    request.scheduled_at_ms = Some(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis() as u64
            + 60000,
    );
    let task = store.enqueue(request).await.unwrap();
    let runner = QueueRunner::new(store.clone());
    assert_eq!(runner.run_queued(1).await.unwrap().started, 0);
    assert!(!dir.path().join("scheduled.bin").exists());
    let mut task = store
        .set_state(&task.id, DownloadState::Paused)
        .await
        .unwrap();
    task.scheduled_at_ms = Some(1);
    store.update(task.clone()).await.unwrap();
    assert_eq!(runner.run_queued(1).await.unwrap().started, 0);
    let report = runner.run_task(&task.id).await.unwrap();
    assert_eq!(report.task.state, DownloadState::Finished);
    assert_eq!(report.task.scheduled_at_ms, None);
    assert_eq!(
        fs::read(dir.path().join("scheduled.bin")).await.unwrap(),
        b"scheduled"
    );
    server.abort();
}

#[tokio::test]
async fn aborting_torrent_future_releases_runtime_handle() {
    let dir = tempfile::tempdir().unwrap();
    let mut torrent = b"d4:infod6:lengthi4e4:name8:file.bin12:piece lengthi4e6:pieces20:".to_vec();
    torrent.extend([0; 20]);
    torrent.extend(b"ee");
    let source = dir.path().join("source.torrent");
    fs::write(&source, torrent).await.unwrap();
    let task_id = uuid::Uuid::new_v4().to_string();
    let mut request = DownloadRequest::new(source.to_string_lossy(), dir.path().join("output"));
    request.task_id = Some(task_id.clone());
    let transfer = tokio::spawn(async move { DownloadEngine::new().download(request).await });
    tokio::time::timeout(Duration::from_secs(8), async {
        while crate::torrent_details::runtime_details(&task_id).is_none() {
            assert!(
                !transfer.is_finished(),
                "torrent must register before completion"
            );
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    transfer.abort();
    assert!(transfer.await.unwrap_err().is_cancelled());
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(
        crate::torrent_details::runtime_details(&task_id).is_none(),
        "aborted transfer leaked its runtime handle"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn output_parent_symlink_cannot_create_files_outside_root() {
    let dir = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    fs::create_dir(dir.path().join("Bundle")).await.unwrap();
    std::os::unix::fs::symlink(outside.path(), dir.path().join("Bundle/sub")).unwrap();
    let request = DownloadRequest::new(
        "magnet:?xt=urn:btih:0123456789012345678901234567890123456789",
        dir.path(),
    );
    assert!(
        claim_paths(
            &request,
            vec![dir.path().join("Bundle/sub/new/file.bin")],
            false
        )
        .await
        .is_err()
    );
    assert_eq!(std::fs::read_dir(outside.path()).unwrap().count(), 0);
    assert!(
        claim_paths(
            &request,
            vec![dir.path().join("Bundle/normal/file.bin")],
            false
        )
        .await
        .is_ok()
    );
}

#[cfg(unix)]
#[tokio::test]
async fn queue_symlink_is_rejected_without_replacing_the_alias() {
    let dir = tempfile::tempdir().unwrap();
    let original = TaskStore::new(dir.path().join("queue.json"));
    let task = original
        .enqueue(DownloadRequest::new(
            "https://example.test/file.bin",
            dir.path(),
        ))
        .await
        .unwrap();
    let alias_path = dir.path().join("alias.json");
    std::os::unix::fs::symlink(original.path(), &alias_path).unwrap();
    let alias = TaskStore::new(&alias_path);
    assert!(alias.list().await.is_err());
    assert!(alias.request_restart(&task.id).await.is_err());
    assert!(alias.try_lock_task(&task.id).await.is_err());
    assert!(
        std::fs::symlink_metadata(alias_path)
            .unwrap()
            .file_type()
            .is_symlink()
    );
    assert_eq!(
        original.get(&task.id).await.unwrap().revision,
        task.revision
    );
}

#[tokio::test]
async fn last_modified_checkpoint_does_not_splice_replaced_content() {
    let modified = "Sat, 28 Nov 2026 00:00:00 GMT";
    let (base, server) = serve(move |request| {
        assert!(!request.to_ascii_lowercase().contains("range:"));
        response("200 OK", &format!("Last-Modified: {modified}\r\n"), "NEW!")
    })
    .await;
    let dir = tempfile::tempdir().unwrap();
    let source = format!("{base}/file.bin");
    seed(dir.path(), &source, b"OL").await;
    let checkpoint_path = http_resume_path(&dir.path().join("file.bin"));
    let mut checkpoint: HttpCheckpoint =
        serde_json::from_slice(&fs::read(&checkpoint_path).await.unwrap()).unwrap();
    checkpoint.validator = Some(HttpValidator {
        kind: "last-modified".into(),
        value: modified.into(),
    });
    fs::write(checkpoint_path, serde_json::to_vec(&checkpoint).unwrap())
        .await
        .unwrap();
    let summary = DownloadEngine::new()
        .download(DownloadRequest::new(source, dir.path()))
        .await
        .unwrap();
    assert_eq!(summary.resumed_from, 0);
    assert_eq!(fs::read(summary.output_path).await.unwrap(), b"NEW!");
    server.abort();
}

#[tokio::test]
async fn hls_variant_preview_rejects_oversized_metadata() {
    let (base, server) =
        serve(|_| "HTTP/1.1 200 OK\r\nContent-Length: 8388609\r\nConnection: close\r\n\r\n".into())
            .await;
    let result = hls_variants(&format!("{base}/index.m3u8")).await;
    assert!(result.unwrap_err().to_string().contains("安全大小"));
    server.abort();
}

#[tokio::test]
async fn implicit_ftps_protection_commands_precede_data_transfer() {
    use tokio::io::{AsyncBufReadExt, BufReader};
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let mut socket = BufReader::new(socket);
        socket.get_mut().write_all(b"220 ready\r\n").await.unwrap();
        for expected in ["PBSZ 0\r\n", "PROT P\r\n"] {
            let mut line = String::new();
            socket.read_line(&mut line).await.unwrap();
            assert_eq!(line, expected);
            socket.get_mut().write_all(b"200 ok\r\n").await.unwrap();
        }
    });
    let mut ftp = AsyncFtpStream::connect(address).await.unwrap();
    protect_ftp_data(&mut ftp).await.unwrap();
    server.await.unwrap();
    assert!(matches!(
        map_ftp_data_error(
            Protocol::Ftps,
            suppaftp::FtpError::ConnectionError(std::io::ErrorKind::TimedOut.into())
        ),
        DownloadError::Ftp(_)
    ));
}

#[tokio::test]
async fn transient_store_corruption_cancels_running_transfer_and_settles_after_restore() {
    for restore_after_ms in [600, 2800] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut input = [0; 8192];
            assert!(socket.read(&mut input).await.unwrap() > 0);
            socket
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 1048576\r\nETag: \"v1\"\r\n\r\n")
                .await
                .unwrap();
            for _ in 0..1024 {
                if socket.write_all(&[1; 1024]).await.is_err() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        });
        let dir = tempfile::tempdir().unwrap();
        let store = TaskStore::new(dir.path().join("queue.json"));
        let task = store
            .enqueue(DownloadRequest::new(
                format!("http://{address}/file.bin"),
                dir.path(),
            ))
            .await
            .unwrap();
        let runner = QueueRunner::new(store.clone());
        let run = tokio::spawn(async move {
            runner
                .run_queued_with_options(
                    1,
                    QueueRunnerOptions {
                        retry_attempts: 0,
                        download: DownloadOptions {
                            thread_count: 1,
                            ..Default::default()
                        },
                        ..Default::default()
                    },
                )
                .await
        });
        tokio::time::timeout(Duration::from_secs(3), async {
            while store.get(&task.id).await.unwrap().downloaded_bytes == 0 {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap();
        let snapshot = fs::read(store.path()).await.unwrap();
        fs::write(store.path(), b"{").await.unwrap();
        tokio::time::sleep(Duration::from_millis(restore_after_ms)).await;
        assert_eq!(fs::read(store.path()).await.unwrap(), b"{");
        fs::write(store.path(), snapshot).await.unwrap();
        assert!(
            tokio::time::timeout(Duration::from_secs(4), run)
                .await
                .unwrap()
                .unwrap()
                .is_err()
        );
        store
            .recover_stale_running(Duration::from_secs(300))
            .await
            .unwrap();
        let settled = store.get(&task.id).await.unwrap();
        assert_eq!(settled.state, DownloadState::Paused);
        assert!(store.try_lock_task(&task.id).await.unwrap().is_some());
        let bytes = fs::metadata(dir.path().join("file.bin"))
            .await
            .unwrap()
            .len();
        tokio::time::sleep(Duration::from_millis(350)).await;
        assert_eq!(
            fs::metadata(dir.path().join("file.bin"))
                .await
                .unwrap()
                .len(),
            bytes
        );
        server.abort();
    }
}

#[tokio::test]
async fn resumed_prefix_is_not_reported_as_fresh_download_speed() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut input = [0; 8192];
        assert!(socket.read(&mut input).await.unwrap() > 0);
        socket.write_all(b"HTTP/1.1 206 Partial Content\r\nContent-Length: 1\r\nContent-Range: bytes 65536-65536/65537\r\nETag: \"v1\"\r\n\r\n").await.unwrap();
        std::future::pending::<()>().await;
    });
    let dir = tempfile::tempdir().unwrap();
    let store = TaskStore::new(dir.path().join("queue.json"));
    let source = format!("http://{address}/file.bin");
    let task = store
        .enqueue(DownloadRequest::new(&source, dir.path()))
        .await
        .unwrap();
    let path = dir.path().join("file.bin");
    let bytes = vec![1; 65536];
    drop(claim_output_paths(&task.request(), false).await.unwrap());
    fs::write(&path, &bytes).await.unwrap();
    let mut hasher = Sha256::new();
    hasher.update(&bytes);
    save_http_checkpoint(
        &http_resume_path(&path),
        &sha256_bytes(&source),
        &sha256_bytes(&source),
        Some(HttpValidator {
            kind: "etag".into(),
            value: "\"v1\"".into(),
        }),
        Some(65537),
        65536,
        &hasher,
    )
    .unwrap();
    let runner = QueueRunner::new(store.clone());
    let id = task.id.clone();
    let run = tokio::spawn(async move { runner.run_task(&id).await });
    tokio::time::timeout(Duration::from_secs(3), async {
        while store.get(&task.id).await.unwrap().downloaded_bytes == 0 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(
        store
            .get(&task.id)
            .await
            .unwrap()
            .current_speed_bytes_per_second,
        0
    );
    store
        .set_state(&task.id, DownloadState::Paused)
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(3), run)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    server.abort();
}

#[test]
fn hls_credentials_are_not_forwarded_to_other_origins() {
    let base = Url::parse("https://user:secret@example.test/master.m3u8").unwrap();
    assert_eq!(
        hls_resource_url(&base, "https://example.test/segment")
            .unwrap()
            .username(),
        "user"
    );
    assert_eq!(
        hls_resource_url(&base, "https://other.test/segment")
            .unwrap()
            .username(),
        ""
    );
    assert_eq!(
        hls_resource_url(&base, "http://example.test/segment")
            .unwrap()
            .username(),
        ""
    );
}

#[tokio::test]
async fn hls_cache_head_transport_failure_falls_back_to_get() {
    let (base, server) = serve(|request| {
        if request.starts_with("HEAD ") {
            String::new()
        } else {
            response("200 OK", "", "BODY")
        }
    })
    .await;
    let url = Url::parse(&format!("{base}/segment")).unwrap();
    let cached = HlsCacheSegmentMetadata {
        index: 0,
        url_sha256: sha256_bytes(url.as_str()),
        media_sequence: 0,
        byte_range: None,
        cached_length: Some(4),
        cached_sha256: Some(sha256_bytes(b"OLD!")),
        key_identity: None,
        remote_etag: Some("\"v1\"".into()),
        final_url_sha256: Some(sha256_bytes(url.as_str())),
    };
    let engine = DownloadEngine::new();
    assert!(
        !engine
            .hls_cached_entity_is_current(&url, Some(&cached), &None)
            .await
            .unwrap()
    );
    assert_eq!(
        engine
            .fetch_hls_segment_bytes(url, None, DownloadSpeedLimiter::new(None), None)
            .await
            .unwrap(),
        b"BODY"
    );
    server.abort();
}

#[tokio::test]
async fn hls_cached_bytes_are_refetched_after_remote_entity_change() {
    let playlist = "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nsegment\n#EXT-X-ENDLIST\n";
    let (base, server) = serve(move |request| {
        if request.starts_with("GET /movie.m3u8 ") {
            response("200 OK", "", playlist)
        } else if request.starts_with("HEAD ") {
            response("200 OK", "ETag: \"v2\"\r\n", "")
        } else {
            response("200 OK", "ETag: \"v2\"\r\n", "NEW!")
        }
    })
    .await;
    let dir = tempfile::tempdir().unwrap();
    let mut request = DownloadRequest::new(format!("{base}/movie.m3u8"), dir.path());
    request.hls_keep_transport_stream = Some(true);
    drop(claim_output_paths(&request, false).await.unwrap());
    let cache = hls_segment_cache_dir(&dir.path().join("movie.mp4"));
    fs::create_dir_all(&cache).await.unwrap();
    fs::write(hls_segment_cache_file(&cache, 0), b"OLD!")
        .await
        .unwrap();
    let url = Url::parse(&request.source).unwrap();
    let specs = vec![HlsSegmentSpec {
        index: 0,
        url: url.join("segment").unwrap(),
        media_sequence: 0,
        key: None,
        byte_range: None,
    }];
    let mut manifest = hls_cache_manifest(&url, playlist, &specs);
    manifest.segments[0].cached_length = Some(4);
    manifest.segments[0].cached_sha256 = Some(sha256_bytes(b"OLD!"));
    manifest.segments[0].remote_etag = Some("\"v1\"".into());
    manifest.segments[0].final_url_sha256 = Some(sha256_bytes(specs[0].url.as_str()));
    write_hls_cache_manifest(&cache, &manifest).await.unwrap();
    let result = DownloadEngine::new().download(request).await.unwrap();
    assert_eq!(fs::read(result.output_path).await.unwrap(), b"NEW!");
    server.abort();
}

#[cfg(unix)]
#[tokio::test]
async fn torrent_output_claim_rejects_owned_hardlink_before_engine_writes() {
    let dir = tempfile::tempdir().unwrap();
    let request = DownloadRequest::new(
        "magnet:?xt=urn:btih:0123456789012345678901234567890123456789",
        dir.path(),
    );
    let path = dir.path().join("selected.bin");
    drop(
        claim_paths(&request, vec![path.clone()], false)
            .await
            .unwrap(),
    );
    let victim = dir.path().join("victim");
    fs::write(&victim, b"KEEP").await.unwrap();
    std::fs::hard_link(&victim, &path).unwrap();
    assert!(claim_paths(&request, vec![path], false).await.is_err());
    assert_eq!(fs::read(victim).await.unwrap(), b"KEEP");
}

#[tokio::test]
async fn smb_stalled_handshake_can_be_cancelled() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("smb://{}/share/file.bin", listener.local_addr().unwrap());
    let (connected, accepted) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let (_socket, _) = listener.accept().await.unwrap();
        let _ = connected.send(());
        std::future::pending::<()>().await;
    });
    let dir = tempfile::tempdir().unwrap();
    let cancel = CancelToken::default();
    let operation = tokio::spawn({
        let cancel = cancel.clone();
        let request = DownloadRequest::new(source, dir.path());
        async move {
            DownloadEngine::new()
                .download_with_control(request, None, Some(cancel))
                .await
        }
    });
    accepted.await.unwrap();
    cancel.cancel();
    let result = tokio::time::timeout(Duration::from_secs(2), operation).await;
    server.abort();
    assert!(matches!(
        result.unwrap().unwrap(),
        Err(DownloadError::Paused)
    ));
}

#[tokio::test]
async fn smb_trailing_slash_locks_actual_output() {
    let dir = tempfile::tempdir().unwrap();
    fs::write(dir.path().join("file.bin"), b"KEEP")
        .await
        .unwrap();
    let request = DownloadRequest::new("smb://nas/share/file.bin/", dir.path());
    assert!(claim_output_paths(&request, false).await.is_err());
}

#[tokio::test]
async fn failed_attempt_preserves_persisted_progress() {
    let dir = tempfile::tempdir().unwrap();
    let store = TaskStore::new(dir.path().join("queue.json"));
    let task = store
        .enqueue(DownloadRequest::new("http://example.test/a", dir.path()))
        .await
        .unwrap();
    let mut attempt = store
        .set_state(&task.id, DownloadState::Running)
        .await
        .unwrap();
    store
        .set_progress_if_running(&task.id, 64, Some(128), 12)
        .await
        .unwrap();
    attempt.fail("broken connection");
    let failed = store.finish_attempt(attempt, None).await.unwrap();
    assert_eq!(
        (failed.downloaded_bytes, failed.total_bytes),
        (64, Some(128))
    );
    assert_eq!(failed.current_speed_bytes_per_second, 0);
}

#[tokio::test]
async fn empty_existing_store_is_corruption_not_an_empty_queue() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("queue.json");
    fs::write(&path, []).await.unwrap();
    let store = TaskStore::new(&path);
    assert!(store.list().await.is_err());
    assert!(
        store
            .enqueue(DownloadRequest::new("http://example.test/a", dir.path()))
            .await
            .is_err()
    );
    assert!(fs::read(path).await.unwrap().is_empty());
}

#[tokio::test]
async fn hls_same_origin_subresources_keep_authentication() {
    let (base, server) = serve(|request| {
        if !request
            .to_ascii_lowercase()
            .contains("authorization: basic dxnlcjpwyxnz")
        {
            return response("401 Unauthorized", "", "");
        }
        if request.starts_with("GET /segment ") {
            response("200 OK", "", "MEDIA")
        } else {
            response(
                "200 OK",
                "",
                "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nsegment\n#EXT-X-ENDLIST\n",
            )
        }
    })
    .await;
    let dir = tempfile::tempdir().unwrap();
    let source = base.replacen("http://", "http://user:pass@", 1) + "/movie.m3u8";
    let mut request = DownloadRequest::new(source, dir.path());
    request.hls_keep_transport_stream = Some(true);
    let result = DownloadEngine::new().download(request).await;
    server.abort();
    assert_eq!(
        fs::read(result.unwrap().output_path).await.unwrap(),
        b"MEDIA"
    );
}

#[tokio::test]
async fn unowned_outputs_and_symlinks_are_never_overwritten() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("file.bin");
    fs::write(&path, b"KEEP").await.unwrap();
    let request = DownloadRequest::new("http://127.0.0.1:1/file.bin", dir.path());
    assert!(matches!(
        claim_output_paths(&request, false).await,
        Err(DownloadError::OutputConflict(_))
    ));
    assert_eq!(fs::read(&path).await.unwrap(), b"KEEP");
    assert!(claim_output_paths(&request, true).await.is_err());
    let hls = DownloadRequest::new("http://127.0.0.1:1/movie.m3u8", dir.path());
    let cache = dir.path().join(".movie.hls-parts");
    fs::create_dir(&cache).await.unwrap();
    fs::write(cache.join("unrelated"), b"KEEP").await.unwrap();
    assert!(claim_output_paths(&hls, true).await.is_err());
    assert_eq!(fs::read(cache.join("unrelated")).await.unwrap(), b"KEEP");
    #[cfg(unix)]
    {
        fs::remove_file(&path).await.unwrap();
        let outside = dir.path().join("outside.bin");
        fs::write(&outside, b"KEEP").await.unwrap();
        std::os::unix::fs::symlink(&outside, &path).unwrap();
        assert!(claim_output_paths(&request, true).await.is_err());
        assert!(crate::safe_output::open(&path, true, true).is_err());
        assert_eq!(fs::read(&outside).await.unwrap(), b"KEEP");
    }
}

#[tokio::test]
async fn hls_ranges_reject_wrong_offsets_and_stream_200_fallback() {
    let mut headers = reqwest::header::HeaderMap::new();
    headers.insert(CONTENT_RANGE, "bytes 4-7/*".parse().unwrap());
    assert_eq!(content_range(&headers).unwrap(), (4, 7, None));
    assert!(http_content_range(&headers).is_err());
    let (base, server) = serve(|request| {
        if request.starts_with("GET /wrong") {
            response(
                "206 Partial Content",
                "Content-Range: bytes 0-3/8\r\n",
                "BAD!",
            )
        } else {
            response("200 OK", "", "skipGOODtail")
        }
    })
    .await;
    let engine = DownloadEngine::new();
    let range = Some(HlsByteRange {
        offset: 4,
        length: 4,
    });
    assert!(
        engine
            .fetch_hls_segment_bytes(
                Url::parse(&format!("{base}/wrong")).unwrap(),
                range,
                DownloadSpeedLimiter::new(None),
                None
            )
            .await
            .is_err()
    );
    let bytes = engine
        .fetch_hls_segment_bytes(
            Url::parse(&format!("{base}/full")).unwrap(),
            range,
            DownloadSpeedLimiter::new(None),
            None,
        )
        .await
        .unwrap();
    assert_eq!(bytes, b"GOOD");
    server.abort();
}

#[tokio::test]
async fn hls_aes_map_uses_explicit_iv_and_decrypts_before_publication() {
    use aes::cipher::BlockEncryptMut;
    let key = [7_u8; 16];
    let iv = [3_u8; 16];
    let init = b"plain initialization bytes";
    let segment = b"plain media bytes";
    let encrypted_init = cbc::Encryptor::<aes::Aes128>::new(&key.into(), &iv.into())
        .encrypt_padded_vec_mut::<Pkcs7>(init);
    let encrypted_segment = cbc::Encryptor::<aes::Aes128>::new(&key.into(), &iv.into())
        .encrypt_padded_vec_mut::<Pkcs7>(segment);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/encrypted.m3u8", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        loop {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = [0; 2048];
            let length = socket.read(&mut request).await.unwrap();
            let request = String::from_utf8_lossy(&request[..length]);
            let body = if request.starts_with("GET /key ") {
                key.to_vec()
            } else if request.starts_with("GET /init ") {
                encrypted_init.clone()
            } else if request.starts_with("GET /segment ") {
                encrypted_segment.clone()
            } else {
                b"#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:1\n#EXT-X-KEY:METHOD=AES-128,URI=\"key\",IV=0x03030303030303030303030303030303\n#EXT-X-MAP:URI=\"init\"\n#EXTINF:1,\nsegment\n#EXT-X-ENDLIST\n".to_vec()
            };
            socket
                .write_all(
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    )
                    .as_bytes(),
                )
                .await
                .unwrap();
            let _ = socket.write_all(&body).await;
        }
    });
    let dir = tempfile::tempdir().unwrap();
    let result = DownloadEngine::new()
        .download(DownloadRequest::new(source, dir.path()))
        .await
        .unwrap();
    assert_eq!(
        fs::read(result.output_path).await.unwrap(),
        [init.as_slice(), segment.as_slice()].concat()
    );
    server.abort();
}

#[tokio::test]
async fn recursive_external_audio_playlist_is_rejected_before_silent_output() {
    let (base, server) = serve(|_| response("200 OK", "", "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"main\",URI=\"audio.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=1000,AUDIO=\"audio\"\nvideo.m3u8\n")).await;
    let directory = tempfile::tempdir().unwrap();
    let result = DownloadEngine::new()
        .download(DownloadRequest::new(
            format!("{base}/master.m3u8"),
            directory.path(),
        ))
        .await;
    assert!(matches!(result, Err(DownloadError::HlsRemux(_))));
    assert!(!directory.path().join("master.mp4").exists());
    server.abort();
}

#[tokio::test]
async fn encrypted_hls_reuses_only_current_key_and_shares_key_requests() {
    use aes::cipher::BlockEncryptMut;
    for changed_key in [false, true] {
        let key = [7_u8; 16];
        let iv = [0_u8; 16];
        let encrypted = cbc::Encryptor::<aes::Aes128>::new(&key.into(), &iv.into())
            .encrypt_padded_vec_mut::<Pkcs7>(b"NEW!");
        let playlist = "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXT-X-KEY:METHOD=AES-128,URI=\"key\",IV=0x00000000000000000000000000000000\n#EXTINF:1,\na.ts\n#EXTINF:1,\nb.ts\n#EXTINF:1,\nc.ts\n#EXT-X-ENDLIST\n";
        let key_requests = Arc::new(AtomicU64::new(0));
        let segment_requests = Arc::new(AtomicU64::new(0));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let keys = key_requests.clone();
        let segments = segment_requests.clone();
        let server = tokio::spawn(async move {
            loop {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut buffer = [0; 2048];
                let size = socket.read(&mut buffer).await.unwrap();
                let request = String::from_utf8_lossy(&buffer[..size]);
                let body = if request.starts_with("HEAD ") {
                    Vec::new()
                } else if request.starts_with("GET /key ") {
                    keys.fetch_add(1, Ordering::SeqCst);
                    key.to_vec()
                } else if request.starts_with("GET /movie.m3u8 ") {
                    playlist.as_bytes().to_vec()
                } else {
                    segments.fetch_add(1, Ordering::SeqCst);
                    encrypted.clone()
                };
                let header = format!(
                    "HTTP/1.1 200 OK\r\nETag: \"v1\"\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = socket.write_all(header.as_bytes()).await;
                let _ = socket.write_all(&body).await;
            }
        });
        let dir = tempfile::tempdir().unwrap();
        let mut request = DownloadRequest::new(format!("{base}/movie.m3u8"), dir.path());
        request.hls_keep_transport_stream = Some(true);
        drop(claim_output_paths(&request, false).await.unwrap());
        let cache = hls_segment_cache_dir(&dir.path().join("movie.mp4"));
        fs::create_dir_all(&cache).await.unwrap();
        let url = Url::parse(&request.source).unwrap();
        let specs = ["a.ts", "b.ts", "c.ts"]
            .iter()
            .enumerate()
            .map(|(index, name)| HlsSegmentSpec {
                index,
                url: url.join(name).unwrap(),
                media_sequence: index as u64,
                key: None,
                byte_range: None,
            })
            .collect::<Vec<_>>();
        let mut manifest = hls_cache_manifest(&url, playlist, &specs);
        for (index, metadata) in manifest.segments.iter_mut().enumerate() {
            let cached = if changed_key { b"OLD!" } else { b"NEW!" };
            fs::write(hls_segment_cache_file(&cache, index), cached)
                .await
                .unwrap();
            metadata.cached_length = Some(4);
            metadata.cached_sha256 = Some(sha256_bytes(cached));
            metadata.remote_etag = Some("\"v1\"".into());
            metadata.final_url_sha256 = Some(sha256_bytes(specs[index].url.as_str()));
            metadata.key_identity = Some(sha256_bytes(
                [if changed_key { [9; 16] } else { key }, iv].concat(),
            ));
        }
        write_hls_cache_manifest(&cache, &manifest).await.unwrap();
        let result = DownloadEngine::new()
            .download_with_options(request, DownloadOptions::new(4, None))
            .await
            .unwrap();
        assert_eq!(fs::read(result.output_path).await.unwrap(), b"NEW!NEW!NEW!");
        assert_eq!(key_requests.load(Ordering::SeqCst), 1);
        assert_eq!(
            segment_requests.load(Ordering::SeqCst),
            if changed_key { 3 } else { 0 }
        );
        server.abort();
    }
}

#[tokio::test]
async fn ftp_banner_and_sftp_handshake_can_be_paused() {
    for protocol in ["ftp", "sftp"] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let source = format!(
            "{protocol}://user:password@127.0.0.1:{}/file.bin",
            listener.local_addr().unwrap().port()
        );
        let (ready, connected) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let (_socket, _) = listener.accept().await.unwrap();
            let _ = ready.send(());
            std::future::pending::<()>().await;
        });
        let dir = tempfile::tempdir().unwrap();
        let cancel = CancelToken::default();
        let engine = DownloadEngine::new();
        let run = tokio::spawn({
            let cancel = cancel.clone();
            let request = DownloadRequest::new(source, dir.path());
            async move {
                engine
                    .download_with_control(request, None, Some(cancel))
                    .await
            }
        });
        tokio::time::timeout(Duration::from_secs(3), connected)
            .await
            .expect("test server must accept the connection")
            .unwrap();
        cancel.cancel();
        let result = tokio::time::timeout(Duration::from_secs(2), run)
            .await
            .unwrap()
            .unwrap();
        assert!(
            matches!(result, Err(DownloadError::Paused)),
            "{protocol}: {result:?}"
        );
        server.abort();
    }
}

#[tokio::test]
async fn protocol_checkpoint_rejects_remote_changes_and_tampered_prefixes() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("file.bin");
    fs::write(&file, b"NEtail").await.unwrap();
    let validator = Some(HttpValidator {
        kind: "ftp-mtime".into(),
        value: "1".into(),
    });
    let mut hasher = Sha256::new();
    hasher.update(b"NE");
    save_protocol_checkpoint(&file, "source", validator.clone(), Some(4), 2, &hasher).unwrap();
    assert_eq!(
        trusted_protocol_prefix(&file, "source", &validator, Some(4), &None)
            .await
            .unwrap()
            .0,
        2
    );
    assert_eq!(
        trusted_protocol_prefix(&file, "changed", &validator, Some(4), &None)
            .await
            .unwrap()
            .0,
        0
    );
    assert_eq!(
        trusted_protocol_prefix(&file, "source", &None, Some(4), &None)
            .await
            .unwrap()
            .0,
        0
    );
    fs::write(&file, b"OLtail").await.unwrap();
    assert_eq!(
        trusted_protocol_prefix(&file, "source", &validator, Some(4), &None)
            .await
            .unwrap()
            .0,
        0
    );
}

pub(crate) async fn serve(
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

pub(crate) fn response(status: &str, headers: &str, body: &str) -> String {
    format!(
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\n{headers}Connection: close\r\n\r\n{body}",
        body.len()
    )
}

async fn seed(dir: &Path, source: &str, bytes: &[u8]) {
    fs::write(
        dir.join(".file.bin.fluxdown-owner"),
        sha256_bytes(format!("direct\n{source}").as_bytes()),
    )
    .await
    .unwrap();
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
        fs::write(
            dir.path().join(".file.bin.fluxdown-owner"),
            sha256_bytes(format!("direct\n{source}").as_bytes()),
        )
        .await
        .unwrap();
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
    drop(claim_output_paths(&done.request(), false).await.unwrap());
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
