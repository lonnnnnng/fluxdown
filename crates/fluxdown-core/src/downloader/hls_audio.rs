use super::*;

impl DownloadEngine {
    pub(super) async fn download_hls_audio(
        &self,
        request: DownloadRequest,
        output_name: String,
        video: Url,
        audio: Url,
        progress: Option<ProgressCallback>,
        cancel: Option<CancelToken>,
        options: DownloadOptions,
    ) -> Result<DownloadSummary, DownloadError> {
        if request
            .hls_keep_transport_stream
            .unwrap_or(options.hls_keep_transport_stream)
        {
            return Err(DownloadError::HlsRemux(
                "外置音轨需要合并为 MP4，请关闭保留 TS".into(),
            ));
        }
        let output = hls_mp4_output_name(&request.output_dir.join(output_name));
        let tracks = request.output_dir.join(format!(
            ".{}.hls-tracks",
            output.file_stem().unwrap_or_default().to_string_lossy()
        ));
        let bundle = output.with_extension("hlsbundle");
        fs::create_dir_all(&tracks).await?;
        let base_options = options
            .clone()
            .with_hls_options(None, true)
            .with_hls_native_finalize(false)
            .with_restart_existing(false);
        let video_progress = progress.clone();
        let mut video_request = DownloadRequest::new(video.as_str(), &tracks);
        video_request.file_name = Some("video.mp4".into());
        video_request.hls_keep_transport_stream = Some(true);
        video_request.task_id = request.task_id.clone();
        inherit_track_owner(&request, &mut video_request, "video").await?;
        let _video_guards = claim_paths(
            &video_request,
            output_file_candidates_for_protocol(&video_request, Protocol::M3u8),
            false,
        )
        .await?;
        // 作者: long。音视频分开保留各自的缓存/身份，顺序传输累计真实字节；封装失败不删除可重用输入。
        let video_result = Box::pin(self.download_m3u8(
            video_request,
            video_progress,
            cancel.clone(),
            base_options.clone(),
        ))
        .await?;
        let video_bytes = video_result.bytes_written;
        let audio_progress = progress.map(|callback| {
            Arc::new(move |value: DownloadProgress| {
                callback(DownloadProgress {
                    downloaded_bytes: video_bytes + value.downloaded_bytes,
                    total_bytes: None,
                })
            }) as ProgressCallback
        });
        let mut audio_request = DownloadRequest::new(audio.as_str(), &tracks);
        audio_request.file_name = Some("audio.mp4".into());
        audio_request.hls_keep_transport_stream = Some(true);
        audio_request.task_id = request.task_id.clone();
        inherit_track_owner(&request, &mut audio_request, "audio").await?;
        let _audio_guards = claim_paths(
            &audio_request,
            output_file_candidates_for_protocol(&audio_request, Protocol::M3u8),
            false,
        )
        .await?;
        let audio_result = Box::pin(self.download_m3u8(
            audio_request,
            audio_progress,
            cancel.clone(),
            base_options,
        ))
        .await?;
        let size = video_result.bytes_written + audio_result.bytes_written;
        disk_space::check(&request.output_dir, size)?;
        if options.hls_native_finalize {
            let manifest = serde_json::json!({"version":1,"video":video_result.output_path.strip_prefix(&request.output_dir).unwrap(),"audio":audio_result.output_path.strip_prefix(&request.output_dir).unwrap()});
            crate::store::persist_atomically(
                &bundle,
                &serde_json::to_vec(&manifest).map_err(std::io::Error::other)?,
            )?;
            return Ok(DownloadSummary {
                protocol: Protocol::M3u8,
                backend: Backend::BuiltIn,
                display_name: display_name_from_path(&bundle),
                output_path: bundle,
                bytes_written: size,
                resumed_from: 0,
                total_bytes: Some(size),
                segments_written: None,
                sha256: None,
            });
        }
        // 作者: long。合并半成品不能续传，用本次独立目录托管；失败、取消或 Future 被丢弃时均释放，保留可复用轨道。
        let merge_directory = tempfile::Builder::new()
            .prefix(".fluxdown-hls-merge-")
            .tempdir_in(&request.output_dir)?;
        let temporary = merge_directory.path().join("merge.mp4");
        let result = Command::new("ffmpeg")
            .kill_on_drop(true)
            .args(["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i"])
            .arg(&video_result.output_path)
            .arg("-i")
            .arg(&audio_result.output_path)
            .args([
                "-map",
                "0:v:0",
                "-map",
                "1:a:0",
                "-c",
                "copy",
                "-movflags",
                "+faststart",
            ])
            .arg(&temporary)
            .output()
            .await?;
        if is_cancelled(&cancel) {
            return Err(DownloadError::Paused);
        }
        if !result.status.success() {
            return Err(DownloadError::HlsRemux(
                String::from_utf8_lossy(&result.stderr).into_owned(),
            ));
        }
        let bytes = fs::metadata(&temporary).await?.len();
        if bytes == 0 {
            return Err(DownloadError::HlsRemux("音视频合并输出为空".into()));
        }
        fs::rename(&temporary, &output).await?;
        let _ = fs::remove_dir_all(&tracks).await;
        Ok(DownloadSummary {
            protocol: Protocol::M3u8,
            backend: Backend::BuiltIn,
            display_name: display_name_from_path(&output),
            output_path: output,
            bytes_written: bytes,
            resumed_from: 0,
            total_bytes: Some(bytes),
            segments_written: None,
            sha256: None,
        })
    }
}

async fn inherit_track_owner(
    parent: &DownloadRequest,
    track: &mut DownloadRequest,
    role: &str,
) -> Result<(), DownloadError> {
    // 作者: long。调用处已持父任务 tracks 目录锁；只在其私有目录内沿用旧轨道归属，外层 claim_paths 仍拒绝未知目录。
    // 旧版本由子 URL 生成摘要，换源后不能推算；保留已标记轨道的摘要，再由普通 claim_paths 核对全部产物。
    let mut owner = None;
    for path in output_file_candidates_for_protocol(track, Protocol::M3u8) {
        if fs::symlink_metadata(&path).await.is_err() {
            continue;
        }
        let marker = path.with_file_name(format!(
            ".{}.fluxdown-owner",
            path.file_name().unwrap_or_default().to_string_lossy()
        ));
        let marker = crate::safe_output::open_async(&marker, false, false).await?;
        let mut value = String::new();
        marker.take(65).read_to_string(&mut value).await?;
        if value.len() != 64
            || !value.bytes().all(|byte| byte.is_ascii_hexdigit())
            || owner.as_ref().is_some_and(|previous| previous != &value)
        {
            return Err(DownloadError::OutputConflict(path.display().to_string()));
        }
        owner = Some(value);
    }
    track.output_owner = Some(owner.unwrap_or_else(|| {
        sha256_bytes(
            format!(
                "{}\n{role}",
                parent.output_owner.as_deref().unwrap_or_default()
            )
            .as_bytes(),
        )
    }));
    Ok(())
}
