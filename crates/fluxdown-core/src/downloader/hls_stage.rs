use super::*;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub(super) struct CompletedTrack {
    file_name: String,
    bytes: u64,
    sha256: String,
    init_sha256: String,
}

async fn digest(path: &Path, cancel: &Option<CancelToken>) -> Result<(u64, String), DownloadError> {
    let mut file = crate::safe_output::open_async(path, false, false).await?;
    let mut buffer = vec![0; 64 * 1024];
    let mut hash = Sha256::new();
    let mut length = 0;
    loop {
        if is_cancelled(cancel) {
            return Err(DownloadError::Paused);
        }
        let count = file.read(&mut buffer).await?;
        if count == 0 {
            break;
        }
        length += count as u64;
        hash.update(&buffer[..count]);
    }
    Ok((length, format!("{:x}", hash.finalize())))
}

pub(super) async fn record(
    path: &Path,
    init: &str,
    cancel: &Option<CancelToken>,
) -> Result<CompletedTrack, DownloadError> {
    let (bytes, sha256) = digest(path, cancel).await?;
    Ok(CompletedTrack {
        file_name: path
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned(),
        bytes,
        sha256,
        init_sha256: init.into(),
    })
}

impl DownloadEngine {
    pub(super) async fn reuse_hls_track(
        &self,
        path: &Path,
        init: &str,
        manifest: &HlsCacheManifest,
        segments: &[HlsSegmentSpec],
        playlist: &Url,
        playlist_text: &str,
        cancel: &Option<CancelToken>,
    ) -> Result<Option<u64>, DownloadError> {
        let Some(completed) = &manifest.completed_track else {
            return Ok(None);
        };
        if path.file_name().and_then(|name| name.to_str()) != Some(completed.file_name.as_str())
            || completed.init_sha256 != init
        {
            return Ok(None);
        }
        let generations = hls_integrity::key_generations(playlist_text);
        let mut keys = HashMap::<usize, HlsKeyCache>::new();
        let mut identities = std::collections::HashSet::<(String, String, String)>::new();
        let mut entities = Vec::<(Url, HlsCacheSegmentMetadata)>::new();
        // 作者: long。整轨复用仍逐片验证远端强身份及密钥；MAP 已重新下载解密并比摘要，不能仅凭轨道存在跳过资源变化。
        for segment in segments {
            let Some(saved) = manifest.segments.get(segment.index) else {
                return Ok(None);
            };
            let generation = generations
                .get(segment.index)
                .copied()
                .unwrap_or(segment.index);
            let cache = keys.entry(generation).or_default();
            let key_identity = match segment.key.as_ref() {
                Some(key) if key.method == KeyMethod::AES128 => {
                    let key_bytes = self.fetch_hls_key(playlist, key, cache).await?;
                    Some(sha256_bytes(
                        [key_bytes, hls_segment_iv(key, segment.media_sequence)?].concat(),
                    ))
                }
                None => None,
                Some(key) if key.method == KeyMethod::None => None,
                _ => return Ok(None),
            };
            if saved.cached_length.is_none()
                || saved.cached_sha256.is_none()
                || saved.key_identity != key_identity
            {
                return Ok(None);
            }
            // 作者: long。BYTERANGE 多片可引用同一实体；按 URL、强 ETag 和最终地址去重，不能按文件大小或 URL 单独复用。
            if identities.insert((
                segment.url.as_str().to_owned(),
                saved.remote_etag.clone().unwrap_or_default(),
                saved.final_url_sha256.clone().unwrap_or_default(),
            )) {
                entities.push((segment.url.clone(), saved.clone()));
            }
        }
        let engine = self.clone();
        let checks_cancel = cancel.clone();
        let mut checks = stream::iter(entities)
            .map(move |(url, saved)| {
                let engine = engine.clone();
                let cancel = checks_cancel.clone();
                async move {
                    engine
                        .hls_cached_entity_is_current(&url, Some(&saved), &cancel)
                        .await
                }
            })
            .buffer_unordered(4);
        while let Some(current) = checks.next().await {
            if !current? {
                return Ok(None);
            }
        }
        // 作者: long。安全打开拒绝链接；一次流式摘要替代逐分片读盘和整轨重组，损坏轨道退回原恢复路径。
        match digest(path, cancel).await {
            Ok((bytes, hash)) if bytes == completed.bytes && hash == completed.sha256 => {
                Ok(Some(bytes))
            }
            Err(DownloadError::Paused) => Err(DownloadError::Paused),
            _ => Ok(None),
        }
    }
}
