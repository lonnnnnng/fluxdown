use super::*;

#[tokio::test]
async fn torrent_low_limit_accepts_one_protocol_block_and_throttles_the_next() {
    let limits = librqbit::limits::Limits::new(LimitsConfig {
        download_bps: NonZeroU32::new(8192),
        upload_bps: None,
    });
    let block = NonZeroU32::new(16384).unwrap();
    limits
        .prepare_for_download(block)
        .await
        .expect("低速配额必须容纳一个协议块");
    let started = Instant::now();
    tokio::time::timeout(Duration::from_secs(4), limits.prepare_for_download(block))
        .await
        .unwrap()
        .unwrap();
    assert!(started.elapsed() >= Duration::from_millis(1800));
}

#[tokio::test]
async fn cleanup_requires_unchanged_preview_and_keeps_unmanaged_files() {
    let root = tempfile::tempdir().unwrap();
    let mut request = DownloadRequest::new("https://example.test/master.m3u8", root.path());
    request.task_id = Some("cleanup-test".into());
    let mut task = crate::DownloadTask::from_request(request.clone());
    task.state = crate::DownloadState::Paused;
    let guards = claim_output_paths(&request, false).await.unwrap();
    let cache = root.path().join(".master.hls-parts");
    fs::create_dir_all(&cache).await.unwrap();
    fs::write(cache.join("00000000.ts"), b"media")
        .await
        .unwrap();
    fs::write(cache.join("notes.txt"), b"keep").await.unwrap();
    drop(guards);
    let preview = task_storage(&task, false, None).await.unwrap();
    fs::write(cache.join("00000001.ts"), b"new").await.unwrap();
    assert!(
        task_storage(&task, true, preview["previewToken"].as_str())
            .await
            .is_err()
    );
    assert!(cache.join("00000000.ts").exists());
    let preview = task_storage(&task, false, None).await.unwrap();
    task_storage(&task, true, preview["previewToken"].as_str())
        .await
        .unwrap();
    assert_eq!(fs::read(cache.join("notes.txt")).await.unwrap(), b"keep");
    assert!(!cache.join("00000000.ts").exists());
}

#[cfg(unix)]
#[tokio::test]
async fn cleanup_rejects_symlink_targets_without_changing_external_file() {
    let root = tempfile::tempdir().unwrap();
    let external = tempfile::tempdir().unwrap();
    fs::write(external.path().join("file.bin"), b"KEEP")
        .await
        .unwrap();
    let mut request = DownloadRequest::new("https://example.test/file.bin", root.path());
    request.task_id = Some("cleanup-link".into());
    let mut task = crate::DownloadTask::from_request(request.clone());
    task.state = crate::DownloadState::Paused;
    drop(claim_output_paths(&request, false).await.unwrap());
    std::os::unix::fs::symlink(
        external.path().join("file.bin"),
        root.path().join("file.bin"),
    )
    .unwrap();
    assert!(task_storage(&task, false, None).await.is_err());
    assert_eq!(
        fs::read(external.path().join("file.bin")).await.unwrap(),
        b"KEEP"
    );
}

#[tokio::test]
async fn completed_hls_track_reuses_output_but_rejects_changed_entity_and_corruption() {
    use super::regression_tests::{response, serve};
    let version = Arc::new(AtomicU64::new(1));
    let current = version.clone();
    let (base, server) = serve(move |request| {
        let path = request.split_whitespace().nth(1).unwrap_or("");
        if path == "/track.m3u8" {
            return response(
                "200 OK",
                "",
                "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n",
            );
        }
        let generation = current.load(Ordering::SeqCst);
        let body = if generation == 1 { "first" } else { "other" };
        response("200 OK", &format!("ETag: \"v{generation}\"\r\n"), body)
    })
    .await;
    let root = tempfile::tempdir().unwrap();
    let request = DownloadRequest::new(format!("{base}/track.m3u8"), root.path());
    let engine = DownloadEngine::new();
    let options = DownloadOptions::default().with_hls_options(None, true);
    let first = engine
        .download_with_options(request.clone(), options.clone())
        .await
        .unwrap();
    let reused = engine
        .download_with_options(request.clone(), options.clone())
        .await
        .unwrap();
    assert_eq!(reused.resumed_from, 5);
    fs::write(&first.output_path, b"wrong").await.unwrap();
    let repaired = engine
        .download_with_options(request.clone(), options.clone())
        .await
        .unwrap();
    assert_eq!(repaired.resumed_from, 0);
    assert_eq!(fs::read(&first.output_path).await.unwrap(), b"first");
    version.store(2, Ordering::SeqCst);
    let replaced = engine
        .download_with_options(request, options)
        .await
        .unwrap();
    assert_eq!(replaced.resumed_from, 0);
    assert_eq!(fs::read(replaced.output_path).await.unwrap(), b"other");
    server.abort();
}

#[tokio::test]
async fn external_audio_retry_keeps_verified_completed_video_track() {
    use super::regression_tests::{response, serve};
    let fail_audio = Arc::new(AtomicBool::new(true));
    let fail = fail_audio.clone();
    let (base, server) = serve(move |request| {
        let path = request.split_whitespace().nth(1).unwrap_or("");
        let body = match path {
            "/master.m3u8" => "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"English\",DEFAULT=YES,URI=\"audio\"\n#EXT-X-STREAM-INF:BANDWIDTH=1000,AUDIO=\"a\"\nvideo\n",
            "/video" => "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nv.ts\n#EXT-X-ENDLIST\n",
            "/audio" => "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n",
            "/v.ts" => "video",
            "/a.ts" if !fail.load(Ordering::SeqCst) => "audio",
            _ => return response("404 Not Found", "", "unavailable"),
        };
        response("200 OK", "ETag: \"stable\"\r\n", body)
    }).await;
    let root = tempfile::tempdir().unwrap();
    let request = DownloadRequest::new(format!("{base}/master.m3u8"), root.path());
    let options = DownloadOptions::default().with_hls_native_finalize(true);
    let engine = DownloadEngine::new();
    assert!(
        engine
            .download_with_options(request.clone(), options.clone())
            .await
            .is_err()
    );
    let video = root.path().join(".master.hls-tracks/video.ts");
    let old_time = std::time::UNIX_EPOCH + Duration::from_secs(100);
    std::fs::File::options()
        .write(true)
        .open(&video)
        .unwrap()
        .set_times(std::fs::FileTimes::new().set_modified(old_time))
        .unwrap();
    fail_audio.store(false, Ordering::SeqCst);
    engine
        .download_with_options(request, options)
        .await
        .unwrap();
    assert_eq!(
        std::fs::metadata(video).unwrap().modified().unwrap(),
        old_time
    );
    server.abort();
}

#[tokio::test]
async fn external_audio_without_suffix_selects_audio_and_publishes_native_bundle() {
    use super::regression_tests::{response, serve};
    let (base, server) = serve(|request| {
        let path = request.split_whitespace().nth(1).unwrap_or("");
        let body = match path {
            "/master.m3u8" => "#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"audio\",NAME=\"Wrong\",DEFAULT=YES,URI=\"bad\"\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"English\",LANGUAGE=\"en\",DEFAULT=YES,URI=\"audio\"\n#EXT-X-STREAM-INF:BANDWIDTH=1000,AUDIO=\"audio\"\nvideo\n",
            "/video" => "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nv.ts\n#EXT-X-ENDLIST\n",
            "/audio" => "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n",
            "/v.ts" => "video", "/a.ts" => "audio",
            _ => return response("404 Not Found","", "bad"),
        }; response("200 OK","ETag: \"v1\"\r\n",body)
    }).await;
    let root = tempfile::tempdir().unwrap();
    fs::write(root.path().join("stream.mp4"), b"KEEP")
        .await
        .unwrap();
    let mut request = DownloadRequest::new(format!("{base}/master.m3u8"), root.path());
    request.hls_audio_language = Some("en".into());
    let result = DownloadEngine::new()
        .download_with_options(
            request.clone(),
            DownloadOptions::default().with_hls_native_finalize(true),
        )
        .await
        .unwrap();
    assert_eq!(result.output_path.file_name().unwrap(), "master.hlsbundle");
    let bundle: serde_json::Value =
        serde_json::from_slice(&fs::read(result.output_path).await.unwrap()).unwrap();
    assert_eq!(
        fs::read(root.path().join(bundle["video"].as_str().unwrap()))
            .await
            .unwrap(),
        b"video"
    );
    assert_eq!(
        fs::read(root.path().join(bundle["audio"].as_str().unwrap()))
            .await
            .unwrap(),
        b"audio"
    );
    assert_eq!(
        fs::read(root.path().join("stream.mp4")).await.unwrap(),
        b"KEEP"
    );
    request.hls_keep_transport_stream = Some(true);
    assert!(
        DownloadEngine::new()
            .download_with_options(
                request,
                DownloadOptions::default().with_hls_native_finalize(true)
            )
            .await
            .is_err()
    );
    server.abort();
}
