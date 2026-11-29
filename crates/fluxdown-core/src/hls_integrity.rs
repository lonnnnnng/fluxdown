use super::{DownloadError, Key};

pub(super) fn key_generations(playlist: &str) -> Vec<usize> {
    let mut generation = 0;
    let mut segments = Vec::new();
    // 作者: long。相同 URI 的再次 KEY 声明也可能轮换内容；仅同一次声明下的分片共享请求。
    for line in playlist.lines().map(str::trim) {
        if line.starts_with("#EXT-X-KEY:") {
            generation += 1;
        } else if !line.is_empty() && !line.starts_with('#') {
            segments.push(generation);
        }
    }
    segments
}

pub(super) fn initialization_key(playlist: &str) -> Result<Option<Key>, DownloadError> {
    let mut active_key = None;
    let mut first_key = None;
    let mut found_map = false;
    for line in playlist.lines().map(str::trim) {
        if line.starts_with("#EXT-X-KEY:") {
            // 作者: long。使用播放列表解析器读取 KEY 属性；MAP 取声明时的密钥，不能取后续媒体段的密钥。
            let synthetic = format!(
                "#EXTM3U\n#EXT-X-TARGETDURATION:1\n{line}\n#EXTINF:1,\nsegment\n#EXT-X-ENDLIST\n"
            );
            let (_, parsed) = m3u8_rs::parse_media_playlist(synthetic.as_bytes())
                .map_err(|_| DownloadError::InvalidM3u8)?;
            active_key = parsed
                .segments
                .first()
                .and_then(|segment| segment.key.clone());
        } else if line.starts_with("#EXT-X-MAP:") {
            if found_map && active_key != first_key {
                return Err(DownloadError::UnsupportedHlsMap);
            }
            first_key = active_key.clone();
            found_map = true;
        }
    }
    Ok(first_key)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn map_key_is_independent_from_later_media_key() {
        let key = initialization_key("#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"init.key\",IV=0x01\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXT-X-KEY:METHOD=AES-128,URI=\"media.key\",IV=0x02\n#EXTINF:1,\na.m4s\n").unwrap().unwrap();
        assert_eq!(key.uri.as_deref(), Some("init.key"));
        assert_eq!(key.iv.as_deref(), Some("0x01"));
        assert!(initialization_key("#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXT-X-KEY:METHOD=AES-128,URI=\"media.key\"\n").unwrap().is_none());
    }
}
